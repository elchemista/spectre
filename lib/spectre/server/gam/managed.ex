defmodule Spectre.Server.GAM.Managed do
  @moduledoc """
  Standard AgentServer integration with the existing GAM kernel.

  Its authenticated Scope stays private. The trusted application configuration
  declares authority for its represented principal; Agent, Activity and external
  actor provenance is recorded separately. The runtime owns the GAM protocol.

  Mounted Activity runtimes reuse this root-owned integration and its one Domain;
  they do not bootstrap another kernel or copy the authority ledger. Local
  checkpoints and pending intentions remain isolated, and mount restrictions
  cannot widen the root's configured operation authority.
  """
  use GenServer
  alias ExGAM, as: GAM
  alias ExGAM.Domain.Sequencer
  alias Spectre.Server.GAM.Managed.Identity, as: ManagedIdentity

  alias Spectre.Server.GAM.Managed.{
    ActivityOwner,
    Attachment,
    Command,
    Diagnostics,
    Execution,
    Gate,
    Reviewer,
    StorageRecovery
  }

  alias Spectre.Server.Session

  @typedoc false
  @type attachment :: {reference(), reference(), pid()}

  @doc "Starts the standard private Domain integration for an AgentServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    with {:ok, identity} <- ManagedIdentity.normalize(Keyword.get(opts, :identity, %{})) do
      start_owner(Keyword.put(opts, :identity, identity))
    end
  end

  @spec start_owner(keyword()) :: GenServer.on_start()
  defp start_owner(opts) do
    # Allocation may fail after starting linked stores. Link the caller only
    # after bootstrap succeeds, so an expected startup error remains a result.
    case GenServer.start(__MODULE__, opts) do
      {:ok, server} ->
        Process.link(server)
        {:ok, server}

      {:error, _} = error ->
        error
    end
  end

  @doc "Stops intake and drains acquired bridge work before closing owned resources."
  @spec close(pid()) :: :ok | {:error, :shutdown_drain_timeout}
  def close(server) do
    monitor = Process.monitor(server)

    try do
      result = GenServer.call(server, :close, :infinity)

      receive do
        {:DOWN, ^monitor, :process, ^server, _reason} -> result
      end
    catch
      :exit, {:noproc, _} -> :ok
      :exit, {:normal, _} -> :ok
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  @doc false
  def read(server, request, from), do: GenServer.call(server, {:managed_read, request, from})

  @doc false
  def reconcile(server, ref, from), do: GenServer.call(server, {:reconcile, ref, from})

  @doc false
  @spec revoke(pid()) :: {:ok, GAM.Proposal.Result.t()} | {:error, term()}
  def revoke(server), do: GenServer.call(server, :revoke, :infinity)

  @doc false
  @spec dispose(pid(), binary(), GAM.Duty.Disposition.kind(), keyword(), pid()) ::
          {:ok, GAM.Proposal.Result.t()} | {:error, term()}
  def dispose(server, duty_ref, kind, options, caller),
    do: GenServer.call(server, {:dispose, duty_ref, kind, options, caller}, :infinity)

  @doc false
  @spec runtime_checkpoint(pid()) :: {module(), term(), {:managed_agent, binary()}}
  def runtime_checkpoint(server), do: GenServer.call(server, :runtime_checkpoint)

  @doc false
  @spec session(pid()) :: Session.t() | {:error, :untrusted_reset_transport}
  def session(server), do: GenServer.call(server, :session)

  @doc false
  @spec reattach(pid(), attachment(), reference()) ::
          {:ok, Session.t()} | {:error, term()}
  def reattach(server, attachment, control),
    do: GenServer.call(server, {:reattach, attachment, control}, :infinity)

  @doc false
  @spec confirm_attachment(pid()) :: :ok | {:error, atom()}
  def confirm_attachment(server), do: GenServer.call(server, :confirm_attachment)

  @doc false
  def mount_owner(server, root_control), do: GenServer.call(server, {:mount_owner, root_control})

  @doc false
  @spec activity_owner(pid(), :existing | :start) ::
          {:ok, {pid(), reference()} | nil} | {:error, term()}
  def activity_owner(server, mode), do: GenServer.call(server, {:activity_owner, mode})

  @doc false
  @spec register_activity(pid(), reference(), binary()) :: :ok | {:error, term()}
  def register_activity(server, control, ref),
    do: activity_fence(server, control, {:register, ref})

  @doc false
  @spec retire_activity(pid(), reference(), binary()) :: :ok | {:error, term()}
  def retire_activity(server, control, ref),
    do: activity_fence(server, control, {:retire, ref})

  @doc false
  @spec close_activity_show(pid(), reference(), binary()) :: :ok | {:error, term()}
  def close_activity_show(server, control, show_ref) do
    with {:ok, gate} <- GenServer.call(server, {:activity_gate, control}) do
      Gate.close_show(gate, show_ref)
    end
  catch
    :exit, _ -> {:error, :activity_gate_unavailable}
  end

  @doc false
  @spec fence_activity(pid(), reference(), GAM.Domain.Admission.Fence.transition()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def fence_activity(server, control, transition),
    do: activity_fence(server, control, {:advance, transition})

  defp activity_fence(server, control, command) do
    with {:ok, domain, token} <- GenServer.call(server, {:activity_fence, control}) do
      Sequencer.activity_fence(domain, token, command)
    end
  catch
    :exit, _ -> {:error, :activity_fence_unavailable}
  end

  @doc false
  @spec presentation_ready?(pid(), binary()) :: boolean()
  def presentation_ready?(server, ref), do: call_gate(server, :presentation_ready?, [ref]) == true

  @doc false
  @spec prepare_reset(pid(), reference() | nil) ::
          {:ok, %{session: Session.t(), domain: binary()}} | {:error, term()}
  def prepare_reset(server, control \\ nil),
    do: GenServer.call(server, {:prepare_reset, control}, :infinity)

  @doc false
  @spec mark_reset_activating(pid(), binary() | nil) :: :ok | {:error, atom()}
  def mark_reset_activating(_server, nil), do: :ok

  def mark_reset_activating(server, generation),
    do: GenServer.call(server, {:mark_reset_activating, generation})

  @doc false
  @spec resume_reset(pid(), reference() | nil) :: :ok | {:error, term()}
  def resume_reset(server, control \\ nil), do: GenServer.call(server, {:resume_reset, control})

  @doc false
  @spec adopt_reset(pid(), Session.t()) :: :ok | {:error, term()}
  def adopt_reset(server, session), do: GenServer.call(server, {:adopt_reset, session})

  @doc false
  def recover_storage(server, decision), do: GenServer.call(server, {:recover_storage, decision})
  @doc "Returns public Domain references."
  @spec info(pid()) :: map()
  def info(server), do: GenServer.call(server, :info)
  @doc "Queries authoritative GAM state without executing a command."
  @spec view(pid(), pid()) :: {:ok, map()} | {:error, term()}
  def view(server, caller \\ self()), do: GenServer.call(server, {:view, caller})

  @doc false
  @spec diagnostics(pid(), keyword(), pid()) :: {:ok, map()} | {:error, term()}
  def diagnostics(server, opts, caller) do
    server
    |> GenServer.call({:diagnostics, opts, caller})
    |> Diagnostics.normalize_page()
  end

  @doc false
  @spec subscribe(pid(), pid()) :: :ok | {:error, atom()}
  def subscribe(server, caller), do: GenServer.call(server, {:subscribe, caller})

  @doc "Acknowledges rendering through the configured consumer."
  @spec presented(pid(), binary(), pid()) :: :ok | {:error, atom()}
  def presented(server, ref, caller),
    do: call_gate(server, :presented, [ref, caller])

  @doc "Issues one-use, presentation-bound proof of a consumer decision."
  @spec authorize_decision(pid(), binary(), :confirm | :reject, pid()) ::
          {:ok, binary()} | {:error, atom()}
  def authorize_decision(server, ref, decision, caller),
    do: call_gate(server, :authorize, [ref, decision, caller])

  @doc "Records authenticated transport provenance for a reply interpreted by the configured binding."
  @spec authorize_input(pid(), binary(), binary(), pid()) :: {:ok, binary()} | {:error, atom()}
  def authorize_input(server, ref, text, caller),
    do: call_gate(server, :authorize_input, [ref, text, caller])

  @doc false
  @spec bind_consent_event(pid(), binary(), binary()) :: :ok | {:error, term()}
  def bind_consent_event(server, proof, event_id),
    do: call_gate(server, :bind_consent_event, [proof, event_id])

  @doc false
  @spec consent_events(pid()) :: %{optional(binary()) => binary()}
  def consent_events(server) do
    case call_gate(server, :consent_events, []) do
      %{} = events -> events
      {:error, _} -> %{}
    end
  end

  @doc false
  def approval_message(server, message),
    do: call_gate(server, :receive_message, [message])

  @doc false
  def approval_reply(server, id, decision, caller),
    do: call_gate(server, :reply, [id, decision, caller])

  @doc false
  def approval_io(server, operation, client),
    do: call_gate(server, :io, [operation, client])

  @doc false
  def pending_approval(server, ref),
    do: call_gate(server, :pending_decision, [ref])

  defp call_gate(server, operation, args) do
    case GenServer.call(server, :gate) do
      gate when is_pid(gate) -> apply(Gate, operation, [gate | args])
      {:error, _} = error -> error
    end
  catch
    :exit, _ -> {:error, :managed_gate_unavailable}
  end

  @doc false
  def checkpoint_binding(server), do: GenServer.call(server, :checkpoint_binding, :infinity)

  @doc false
  @spec lifecycle_configured?(keyword()) :: boolean()
  def lifecycle_configured?(_), do: true
  @doc false
  @spec execution(pid(), GAM.Act.t()) :: {:ok, map(), map()} | {:error, atom()}
  def execution(server, act), do: GenServer.call(server, {:execution, act})
  @doc false
  @spec propose(term(), map(), map(), keyword()) :: term()
  def propose(operation, args, context, opts),
    do: Command.invoke(:propose, [operation, args], context, opts, operation)

  @doc false
  @spec confirm(map(), Spectre.Input.t(), map(), keyword()) :: term()
  def confirm(pending, input, context, opts),
    do: Command.invoke(:confirm, [pending, input], context, opts, pending.operation)

  @doc false
  @spec reject(map(), Spectre.Input.t(), map(), keyword()) :: term()
  def reject(pending, input, context, opts),
    do: Command.invoke(:reject, [pending, input], context, opts, pending.operation)

  @doc false
  @spec resume(map(), Spectre.Input.t(), map(), keyword()) :: term()
  def resume(pending, input, context, opts),
    do: Command.invoke(:resume, [pending, input], context, opts, pending.operation)

  @doc false
  @spec explain(map(), Spectre.Input.t(), map(), keyword()) :: term()
  def explain(pending, input, context, opts), do: resume(pending, input, context, opts)
  @doc false
  @spec record_lifecycle(map(), map(), keyword()) :: term()
  def record_lifecycle(event, context, opts),
    do: Command.invoke(:record_lifecycle, [event], context, opts)

  @doc false
  @spec recover_command(binary(), map(), keyword()) :: term()
  def recover_command(id, context, opts),
    do: Command.invoke(:recover_command, [id], context, opts)

  @doc false
  @spec release_command(binary(), map(), keyword()) :: term()
  def release_command(id, context, opts),
    do: Command.invoke(:release_command, [id], context, opts)

  @doc false
  @spec resolve_result(map(), map(), keyword()) :: term()
  def resolve_result(reference, context, opts),
    do: Command.invoke(:resolve_result, [reference], context, opts)

  @doc false
  @spec resolve_command_result(binary(), map(), map(), keyword()) :: term()
  def resolve_command_result(id, reference, context, opts),
    do: Command.invoke(:resolve_command_result, [id, reference], context, opts)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Attachment.open(opts)
  end

  @impl true
  def handle_call(:session, {caller, _}, state) do
    if caller == state.options[:runtime],
      do: {:reply, state.session, state},
      else: {:reply, {:error, :untrusted_reset_transport}, state}
  end

  def handle_call(:confirm_attachment, {caller, _}, state) do
    if caller == state.options[:runtime] and not state.closing,
      do: {:reply, :ok, %{state | attachment_confirmed: true}},
      else: {:reply, {:error, :untrusted_reattachment}, state}
  end

  def handle_call({:reattach, attachment, control}, from, state) do
    # A call may arrive before the previous runtime's monitor notification.
    # Wait for the exit reason and for work using its control to finish.
    case Attachment.request(state, attachment, control, from) do
      {:ok, next} -> settle_workers(next)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:prepare_reset, control}, {caller, _}, state) do
    if Attachment.authorized?(state, caller, control),
      do: Attachment.reserve_reset(state),
      else: {:reply, {:error, :untrusted_reset_transport}, state}
  end

  def handle_call({:mark_reset_activating, generation}, {caller, _}, state) do
    if caller == state.options[:runtime] and is_reference(state.reset_token) and
         is_binary(generation),
       do: {:reply, :ok, Map.put(state, :reset_activating, generation)},
       else: {:reply, {:error, :untrusted_reset_transport}, state}
  end

  def handle_call({:resume_reset, control}, {caller, _}, state) do
    if Attachment.authorized?(state, caller, control) and
         not Map.has_key?(state, :reset_activating),
       do: {:reply, :ok, Attachment.release_reset(state)},
       else: {:reply, {:error, :untrusted_reset_transport}, state}
  end

  def handle_call({:adopt_reset, session}, {caller, _}, state),
    do: Attachment.adopt_reset(state, session, caller)

  def handle_call({:recover_storage, :retry}, _, %{ephemeral: true} = state),
    do: {:reply, {:error, :ephemeral_history_cannot_be_recovered}, state}

  def handle_call({:recover_storage, decision}, {caller, _}, state) do
    if caller == state.options[:runtime] and decision in [:memory, :retry],
      do: {:reply, :ok, StorageRecovery.schedule(state, decision, 0)},
      else: {:reply, {:error, :untrusted_storage_recovery}, state}
  end

  def handle_call(:checkpoint_binding, _, state) do
    if state.domain,
      do: {:reply, {:ok, state.refs.domain, StorageRecovery.checkpoint(state)}, state},
      else: {:reply, {:error, :gam_storage_unavailable}, state}
  end

  def handle_call(request, _from, %{storage_unavailable: reason} = state)
      when request != :close and request != :info and request != :runtime_checkpoint,
      do: {:reply, {:error, {:gam_storage_unavailable, reason}}, state}

  def handle_call({:mount_owner, control}, _, state) do
    if is_reference(control) and control == state.options[:runtime_control] and not state.closing,
      do: ActivityOwner.obtain(state, :start),
      else: {:reply, {:error, :untrusted_activity_transport}, state}
  end

  def handle_call({:activity_owner, mode}, {caller, _}, state) when mode in [:existing, :start] do
    if caller == state.options[:runtime] and not state.closing and is_nil(state.reset_token),
      do: ActivityOwner.obtain(state, mode),
      else: {:reply, {:error, :untrusted_activity_transport}, state}
  end

  def handle_call(:effect_observer, {worker, _}, state) do
    if match?(%{origin: :activity}, state.workers[worker]),
      do: ActivityOwner.obtain(state, :existing),
      else: {:reply, {:error, :untrusted_activity_transport}, state}
  end

  def handle_call({:activity_fence, control}, _, state) do
    if ActivityOwner.authorized?(state, control) and not state.closing and
         is_nil(state.reset_token) and not is_map_key(state, :storage_recovery),
       do: {:reply, {:ok, state.domain, state.activity_fence_token}, state},
       else: {:reply, {:error, :activity_fence_unavailable}, state}
  end

  def handle_call({:activity_gate, control}, _, state) do
    if ActivityOwner.authorized?(state, control) and is_pid(state.gate),
      do: {:reply, {:ok, state.gate}, state},
      else: {:reply, {:error, :untrusted_activity_transport}, state}
  end

  def handle_call({:managed_read, request, {caller, _} = from}, {runtime, _}, state) do
    if runtime == state.options[:runtime] and caller == state.options[:consumer],
      do: Diagnostics.read(state, from, request),
      else: {:reply, {:error, :untrusted_audit_transport}, state}
  end

  def handle_call({:reconcile, ref, {caller, _} = from}, {runtime, _}, state) do
    if runtime == state.options[:runtime] and caller == state.options[:consumer],
      do: Diagnostics.reconcile(state, from, ref),
      else: {:reply, {:error, :untrusted_governance_transport}, state}
  end

  def handle_call(:revoke, {caller, _}, state) do
    if caller == state.options[:runtime] do
      attrs = %{identity_key: "spectre:managed:revoke:" <> state.refs.domain}
      {:reply, GAM.revoke_mandate(state.scope, state.mandate.ref, attrs), state}
    else
      {:reply, {:error, :untrusted_governance_transport}, state}
    end
  end

  def handle_call({:dispose, duty_ref, kind, options, caller}, {runtime, _}, state) do
    if runtime == state.options[:runtime] and not state.closing,
      do: {:reply, Reviewer.dispose(state, duty_ref, kind, options, caller), state},
      else: {:reply, {:error, :untrusted_governance_transport}, state}
  end

  def handle_call(:runtime_checkpoint, _, state),
    do: {:reply, StorageRecovery.checkpoint(state), state}

  def handle_call(:info, _, state), do: {:reply, state.refs, state}
  def handle_call(:gate, _, state), do: {:reply, state.gate, state}

  def handle_call({:view, caller}, {runtime, _} = from, state) do
    reviewer = if state.reviewer, do: state.reviewer.consumer

    if runtime == state.options[:runtime] and caller in [state.options[:consumer], reviewer],
      do: Diagnostics.query(state, from, :view),
      else: {:reply, {:error, :untrusted_audit_transport}, state}
  end

  def handle_call({:diagnostics, opts, caller}, {runtime, _} = from, state) do
    if runtime == state.options[:runtime] and caller == state.options[:consumer],
      do: Diagnostics.query(state, from, {:diagnostics, opts}),
      else: {:reply, {:error, :untrusted_audit_transport}, state}
  end

  def handle_call({:subscribe, caller}, {runtime, _}, state) do
    if runtime == state.options[:runtime] and caller == state.options[:consumer] do
      {result, state} = Diagnostics.subscribe(state)
      {:reply, result, state}
    else
      {:reply, {:error, :untrusted_audit_transport}, state}
    end
  end

  def handle_call(:close, from, state),
    do: begin_close(%{state | close_waiters: [from | state.close_waiters]})

  def handle_call(:checkout, from, state), do: handle_call({:checkout, nil}, from, state)

  def handle_call({:checkout, control}, from, state),
    do: handle_call({:checkout, control, nil}, from, state)

  def handle_call({:checkout, control, origin}, from, state),
    do: handle_call({:checkout, control, origin, nil}, from, state)

  def handle_call({:checkout, _, _, _}, _, %{storage_recovery: _} = state),
    do: {:reply, {:error, :managed_storage_recovering}, state}

  def handle_call({:checkout, _, _, _}, _, %{reset_token: token} = state) when not is_nil(token),
    do: {:reply, {:error, :reset_busy}, state}

  def handle_call(
        {:checkout, control, origin, command_id},
        {worker, _},
        %{closing: false} = state
      ) do
    Execution.checkout(state, worker, control, origin, command_id)
  end

  def handle_call({:checkout, _, _, _}, _, state),
    do: {:reply, {:error, :managed_domain_closing}, state}

  def handle_call({:execution, act}, _, state),
    do: {:reply, Execution.context(state, act), state}

  @impl true
  def handle_cast({:checkin, worker}, state) do
    {checkout, workers} = Map.pop(state.workers, worker)
    if checkout, do: Process.demonitor(checkout.monitor, [:flush])
    settle_workers(%{state | workers: workers})
  end

  @impl true
  def handle_info({__MODULE__.Recovery, token, decision}, %{token: token} = state) do
    case decision do
      :memory -> {:noreply, StorageRecovery.schedule(state, :memory, 0)}
      {:retry, delay} -> {:noreply, StorageRecovery.schedule(state, :retry, delay)}
      :wait -> {:noreply, state}
    end
  end

  # A replaced Domain (or a failed bootstrap) can finish its notification after
  # recovery. Its incident belongs to that previous storage generation.
  def handle_info({__MODULE__.Recovery, _token, _incident}, state), do: {:noreply, state}

  def handle_info({:recover_storage, token}, %{storage_recovery: {token, decision}} = state)
      when is_reference(token),
      do: settle_workers(%{state | storage_recovery: {:awaiting_workers, decision}})

  def handle_info({:recover_storage, _token}, state), do: {:noreply, state}

  def handle_info({:diagnostic_read, token, result}, state),
    do: {:noreply, Diagnostics.finish(state, token, result)}

  def handle_info({:diagnostic_read_timeout, token}, state),
    do: {:noreply, Diagnostics.finish(state, token, {:error, :diagnostic_source_unavailable})}

  def handle_info({:diagnostics_revision, revision}, state),
    do: {:noreply, Diagnostics.changed(state, revision)}

  def handle_info(:diagnostics_flush, state), do: {:noreply, Diagnostics.flush(state)}

  def handle_info(:diagnostics_resubscribe, state), do: {:noreply, Diagnostics.resubscribe(state)}

  def handle_info({:DOWN, monitor, :process, _, _}, %{diagnostics_monitor: monitor} = state),
    do: {:noreply, Diagnostics.disconnected(state)}

  def handle_info({:DOWN, monitor, :process, _host, _reason}, %{host_monitor: monitor} = state),
    do: begin_close(state)

  def handle_info({:DOWN, monitor, :process, _owner, reason}, %{owner_monitor: monitor} = state) do
    if state.host_monitor && state.attachment_confirmed && not intentional_stop?(reason) do
      Attachment.schedule_timeout(state)
      settle_workers(%{state | owner_monitor: nil})
    else
      begin_close(state)
    end
  end

  def handle_info(
        {:DOWN, monitor, :process, _owner, _reason},
        %{bootstrap_monitor: monitor} = state
      ),
      do: begin_close(state)

  def handle_info({:DOWN, monitor, :process, worker, _}, state) do
    case Diagnostics.read_token(state, monitor) do
      token when is_reference(token) ->
        {:noreply, Diagnostics.finish(state, token, {:error, :diagnostic_source_unavailable})}

      nil ->
        if match?(%{monitor: ^monitor}, Map.get(state.workers, worker)),
          do: settle_workers(%{state | workers: Map.delete(state.workers, worker)}),
          else: {:noreply, state}
    end
  end

  def handle_info(
        {:"ETS-TRANSFER", table, _previous, :activities},
        %{activity_table: table} = state
      ),
      do: {:noreply, state}

  def handle_info({:EXIT, pid, reason}, state) do
    cond do
      match?({^pid, _}, state[:activity_owner]) ->
        {:noreply, ActivityOwner.replace_lost(state)}

      pid == state.options[:runtime] and state.host_monitor ->
        {:noreply, state}

      pid == state.options[:runtime] ->
        begin_close(state)

      pid == state.domain ->
        {:noreply, Map.put(state, :storage_unavailable, reason)}

      pid in [state.gate | state.owned] ->
        {:stop, {:managed_component_stopped, reason}, state}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:reattach_timeout, runtime}, %{owner_monitor: nil} = state) do
    cond do
      runtime != state.options[:runtime] ->
        {:noreply, state}

      state.pending_attachment ->
        Attachment.schedule_timeout(state)
        {:noreply, Attachment.reply(state, {:error, :managed_reattach_timeout})}

      true ->
        begin_close(state)
    end
  end

  def handle_info({:reattach_timeout, _token}, state), do: {:noreply, state}

  def handle_info(:drain_timeout, state) do
    Enum.each(state.close_waiters, &GenServer.reply(&1, {:error, :shutdown_drain_timeout}))
    {:stop, :normal, %{state | close_waiters: []}}
  end

  defp intentional_stop?(reason),
    do: reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)

  # Shutdown takes precedence, storage replacement waits for every checkout,
  # and a new Root can attach once only Activity workers remain.
  defp settle_workers(%{closing: true} = state), do: finish_close(state)

  defp settle_workers(
         %{storage_recovery: {:awaiting_workers, decision}, workers: workers} = state
       )
       when map_size(workers) == 0 do
    case StorageRecovery.recover(state, decision) do
      {:noreply, next} when not is_map_key(next, :storage_recovery) -> settle_workers(next)
      result -> result
    end
  end

  defp settle_workers(
         %{owner_monitor: nil, workers: workers, pending_attachment: pending} = state
       )
       when not is_nil(pending) do
    if Enum.any?(workers, fn {_pid, checkout} -> checkout.origin == :root end),
      do: {:noreply, state},
      else: Attachment.settle(state, pending)
  end

  defp settle_workers(state), do: {:noreply, state}

  @spec finish_close(map()) :: {:noreply, map()} | {:stop, :normal, map()}
  defp finish_close(%{closing: true, workers: workers} = state) when map_size(workers) == 0 do
    Enum.each(state.close_waiters, &GenServer.reply(&1, :ok))
    {:stop, :normal, %{state | close_waiters: []}}
  end

  defp finish_close(state), do: {:noreply, state}

  defp begin_close(%{closing: true} = state), do: finish_close(state)

  defp begin_close(state) do
    Process.send_after(
      self(),
      :drain_timeout,
      Keyword.get(state.options, :shutdown_timeout, 30_000)
    )

    state
    |> Attachment.reply({:error, :managed_domain_closing})
    |> Map.put(:closing, true)
    |> finish_close()
  end

  @impl true
  def format_status(status) do
    state = status.state

    %{
      status
      | state: %{
          domain_ref: state.refs.domain,
          closing: state.closing,
          active_workers: map_size(state.workers),
          operations: Map.keys(state.operations)
        }
    }
  end

  @impl true
  def terminate(reason, state) do
    if reason != :storage_recovery do
      case state[:activity_owner] do
        {pid, _} -> Process.exit(pid, :shutdown)
        nil -> :ok
      end
    end

    StorageRecovery.close_resources(state)
    if reason != :storage_recovery, do: Attachment.unregister(state)
    :ok
  end
end
