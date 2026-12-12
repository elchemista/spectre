defmodule Spectre.Server.GAM.Managed.Attachment do
  @moduledoc false

  alias ExGAM, as: GAM
  alias Spectre.Server.GAM.Managed
  alias Spectre.Server.GAM.Managed.{Bootstrap, Gate, StorageRecovery}
  alias Spectre.Server.{Session, TaskGuard}

  # The Registry identity must survive a runtime restart. A candidate for
  # reset registers only when the Root has adopted its session.
  @spec open(keyword()) :: {:ok, map()} | {:stop, term()}
  def open(opts) do
    with :ok <- register_initial_attachment(opts), do: open_owner(opts)
  end

  defp open_owner(opts) do
    owner_monitor = Process.monitor(Keyword.fetch!(opts, :runtime))
    host_monitor = monitor_attachment_host(opts)
    {bootstrap_monitor, guardian} = monitor_bootstrap_owner(opts)
    result = Bootstrap.open(opts, self())
    TaskGuard.stop(guardian)

    case result do
      {:ok, state} ->
        {:ok,
         Map.merge(state, %{
           workers: %{},
           reset_token: nil,
           closing: false,
           close_waiters: [],
           owner_monitor: owner_monitor,
           host_monitor: host_monitor,
           attachment_confirmed: false,
           pending_attachment: nil,
           bootstrap_monitor: bootstrap_monitor
         })}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @spec monitor_bootstrap_owner(keyword()) :: {reference() | nil, pid() | nil}
  defp monitor_bootstrap_owner(opts) do
    owner = opts[:bootstrap_owner]

    if is_pid(owner) do
      # init cannot handle a monitor message while an adapter call is blocked.
      # Once bootstrap returns, the ordinary owner monitor handles cleanup.
      {:ok, guardian} = TaskGuard.start(owner, self())
      {Process.monitor(owner), guardian}
    else
      {nil, nil}
    end
  end

  defp register_initial_attachment(opts) do
    if opts[:bootstrap_owner], do: :ok, else: register_attachment(opts)
  end

  defp register_attachment(opts) do
    case opts[:managed_attachment] do
      {slot, proof, host}
      when is_reference(slot) and is_reference(proof) and is_pid(host) and node(host) == node() ->
        case Registry.register(Spectre.Server.Registry, {Managed, slot}, nil) do
          {:ok, _} -> :ok
          {:error, {:already_registered, _}} -> {:stop, :managed_attachment_in_use}
        end

      nil ->
        :ok

      _ ->
        {:stop, :invalid_managed_attachment}
    end
  end

  defp monitor_attachment_host(opts) do
    case opts[:managed_attachment] do
      {_slot, _proof, host} -> Process.monitor(host)
      nil -> nil
    end
  end

  @spec unregister(map()) :: :ok
  def unregister(state) do
    case state.options[:managed_attachment] do
      {slot, _proof, _host} -> Registry.unregister(Spectre.Server.Registry, {Managed, slot})
      nil -> :ok
    end
  end

  @spec request(map(), Managed.attachment(), reference(), GenServer.from()) ::
          {:ok, map()} | {:error, term()}
  def request(state, attachment, control, from) do
    cond do
      not reattachment_authorized?(state, attachment, control) ->
        {:error, :untrusted_reattachment}

      state.closing or not state.attachment_confirmed ->
        {:error, :managed_domain_closing}

      state[:reset_activating] ->
        {:error, {:reset_activation_unknown, state.reset_activating, state.session}}

      state.pending_attachment && Process.alive?(elem(state.pending_attachment.from, 0)) ->
        {:error, :managed_reattachment_in_progress}

      true ->
        {:ok, %{state | pending_attachment: %{from: from, control: control}}}
    end
  end

  defp reattachment_authorized?(state, {slot, proof, host} = attachment, control)
       when is_reference(slot) and is_reference(proof) and is_pid(host) and node(host) == node() and
              is_reference(control) do
    state.options[:managed_attachment] == attachment and Process.alive?(host) and
      not Process.alive?(state.options[:runtime])
  end

  defp reattachment_authorized?(_state, _attachment, _control), do: false

  @spec schedule_timeout(map()) :: reference()
  def schedule_timeout(state) do
    timeout = Keyword.get(state.options, :shutdown_timeout, 30_000)
    Process.send_after(self(), {:reattach_timeout, state.options[:runtime]}, timeout)
  end

  @spec reply(map(), term()) :: map()
  def reply(%{pending_attachment: nil} = state, _reply), do: state

  def reply(state, reply) do
    GenServer.reply(state.pending_attachment.from, reply)
    %{state | pending_attachment: nil}
  end

  @spec settle(map(), map()) :: {:noreply, map()}
  def settle(state, pending) do
    runtime = elem(pending.from, 0)

    {reply, state} =
      if Process.alive?(runtime) do
        bind_runtime(state, runtime, pending.control)
      else
        {{:error, :managed_reattachment_abandoned}, state}
      end

    {:noreply, reply(state, reply)}
  end

  defp bind_runtime(state, runtime, control) do
    # The old Root never released the reset worker to activate its candidate.
    # Its existing session and gates can be used again.
    state = if state.reset_token, do: release_reset(state), else: state

    case visit_gates(state, &Gate.rebind(&1, runtime, control)) do
      :ok ->
        owner_monitor = Process.monitor(runtime)
        Process.link(runtime)
        options = [runtime: runtime, runtime_control: control]

        session = %{
          state.session
          | base_options: Keyword.merge(state.session.base_options, options)
        }

        {{:ok, session},
         %{
           state
           | options: Keyword.merge(state.options, options),
             owner_monitor: owner_monitor,
             session: session
         }}

      error ->
        {error, state}
    end
  end

  defp visit_gates(state, operation) do
    Enum.reduce_while(gates(state), :ok, fn gate, :ok ->
      case operation.(gate) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  catch
    :exit, _ -> {:error, :managed_gate_unavailable}
  end

  @spec adopt_reset(map(), Session.t(), pid()) :: {:reply, term(), map()}
  def adopt_reset(state, session, caller) do
    cond do
      caller != state.options[:runtime] ->
        {:reply, {:error, :untrusted_reset_transport}, state}

      not match?(%Session{}, session) or session.domain != state.refs.domain ->
        {:reply, {:error, :invalid_server_session}, state}

      true ->
        case register_attachment(state.options) do
          :ok ->
            if state.bootstrap_monitor, do: Process.demonitor(state.bootstrap_monitor, [:flush])
            session = %{session | base_options: state.session.base_options}

            {:reply, :ok,
             %{state | bootstrap_monitor: nil, session: session, attachment_confirmed: true}}

          {:stop, reason} ->
            {:reply, {:error, reason}, state}
        end
    end
  end

  @spec reserve_reset(map()) :: {:reply, term(), map()}
  def reserve_reset(state) do
    with :ok <- reset_available(state),
         token = make_ref(),
         :ok <- reserve_reset(state, token) do
      {:reply, {:ok, %{session: state.session, domain: state.refs.domain}},
       %{state | reset_token: token}}
    else
      error -> {:reply, error, state}
    end
  end

  @spec reserve_reset(map(), reference()) :: :ok | {:error, term()}
  defp reserve_reset(state, token) do
    with :ok <- visit_gates(state, &Gate.pause_for_reset(&1, token)),
         :ok <- reset_duties_idle(state.scope) do
      :ok
    else
      error ->
        resume_reset_gates(state, token)
        error
    end
  end

  @spec reset_available(map()) :: :ok | {:error, term()}
  defp reset_available(%{closing: true}), do: {:error, :reset_busy}

  defp reset_available(%{reset_token: token}) when not is_nil(token),
    do: {:error, :reset_busy}

  defp reset_available(%{workers: workers}) when map_size(workers) > 0,
    do: {:error, :reset_busy}

  defp reset_available(%{storage_recovery: _}), do: {:error, :reset_busy}

  defp reset_available(%{storage_unavailable: reason}),
    do: {:error, {:gam_storage_unavailable, reason}}

  defp reset_available(_state), do: :ok

  @spec authorized?(map(), pid() | nil, reference() | nil) :: boolean()
  def authorized?(state, caller, control) do
    runtime = state.options[:runtime]

    caller == runtime or
      (is_reference(control) and control == state.options[:runtime_control] and
         Process.alive?(runtime))
  end

  @spec gates(map()) :: [pid()]
  defp gates(state),
    do: [state.gate | if(state.reviewer, do: [state.reviewer.gate], else: [])]

  @spec resume_reset_gates(map(), reference() | nil) :: :ok
  defp resume_reset_gates(_state, nil), do: :ok

  defp resume_reset_gates(state, token) do
    Enum.each(gates(state), fn gate ->
      try do
        Gate.resume_reset(gate, token)
      catch
        :exit, _ -> :ok
      end
    end)

    :ok
  end

  @spec release_reset(map()) :: map()
  def release_reset(state) do
    resume_reset_gates(state, state.reset_token)

    case Map.pop(%{state | reset_token: nil}, :reset_storage_recovery) do
      {{decision, delay}, next} -> StorageRecovery.schedule(next, decision, delay)
      {nil, next} -> next
    end
  end

  @spec reset_duties_idle(GAM.Scope.t()) :: :ok | {:error, term()}
  defp reset_duties_idle(scope) do
    case GenServer.call(scope.domain.server, :unresolved_duties, 5_000) do
      {:ok, false} -> :ok
      {:ok, true} -> {:error, :reconciliation_required}
      {:error, reason} -> {:error, {:gam_storage_unavailable, reason}}
    end
  catch
    :exit, _ -> {:error, :gam_storage_unavailable}
  end
end
