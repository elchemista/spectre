defmodule Spectre.Server.Runtime do
  @moduledoc """
  Internal OTP owner of an agent conversation.

  Applications start through `Spectre.Server.start_link/1`, which owns the
  automatic GAM configuration boundary. Direct runtime construction exists for
  supervised Activity wiring and isolated protocol tests, not application setup.

  Application callbacks run in this process. Routing, cognitive services,
  actor calls and the internal GAM adapter run in monitored workers. Each result
  carries a runtime-owned reference and its original interaction. Application
  callbacks cannot intercept internal worker messages accidentally.
  """
  use GenServer

  alias Spectre.Flow.Port, as: FlowPort
  alias Spectre.Server.GAM.Managed

  alias Spectre.Server.{
    Activities,
    ActivityBinding,
    Checkpoint,
    Command,
    Context,
    Delivery,
    Failure,
    Inbox,
    InputWait,
    Operations,
    PendingLifecycle,
    Reset,
    Session,
    ActivityMounts,
    Tool
  }

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {timeout, opts} = Keyword.pop(opts, :managed_attach_timeout, 5_000)

    start_options =
      opts
      |> Keyword.take([:name, :debug, :spawn_opt, :hibernate_after])
      |> Keyword.put(:timeout, timeout)

    result =
      GenServer.start(
        __MODULE__,
        {opts, self()},
        start_options
      )

    case result do
      {:ok, pid} ->
        Process.link(pid)
        {:ok, pid}

      {:error, _} = error ->
        error

      :ignore ->
        :ignore
    end
  end

  @impl true
  def init({opts, owner}) do
    Process.put({__MODULE__, :startup_owner}, {owner, Process.monitor(owner)})
    init(opts)
  end

  def init(opts) do
    Process.flag(:trap_exit, true)
    Spectre.Server.Registry.register_identity(opts)

    state =
      opts
      |> ActivityMounts.refresh_checkpoint()
      |> initial_state()
      |> Checkpoint.load()
      |> Tool.validate_persisted!()

    cond do
      state.activity && state.opts[:activity_mount] ->
        send(self(), {__MODULE__, state.control, :recover})
        register_activity_mount(state)
        init_application(state)

      state.activity ->
        {:ok, state}

      true ->
        init_root(state)
    end
  catch
    {:managed_gam_start_failed, reason} -> {:stop, reason}
  end

  defp init_root(state) do
    send(self(), {__MODULE__, state.control, :recover})
    state = ActivityBinding.connect(state, :existing)

    case start_activity_mounts(state) do
      {:ok, state} ->
        register_activity_mount(state)
        init_application(state)

      {:error, reason} ->
        {:stop, {:activity_mounts_start_failed, reason}}
    end
  end

  @spec start_activity_mounts(map()) :: {:ok, map()} | {:error, term()}
  defp start_activity_mounts(state) do
    if Keyword.has_key?(state.opts, :activity_mount) or ActivityMounts.mounts(state.agent) == [] do
      {:ok, state}
    else
      with {:ok, gam} <- Spectre.Server.GAM.pin_domain(state.gam, service_context(state, nil)),
           state = ActivityBinding.connect(%{state | gam: gam}, :start),
           {:ok, supervisor} <- ActivityMounts.start_link(state) do
        {:ok, %{state | activity_mount_supervisor: supervisor}}
      end
    end
  end

  @spec register_activity_mount(map()) :: :ok
  defp register_activity_mount(state) do
    case Keyword.get(state.opts, :activity_mount_parent) do
      {parent, token} ->
        send(
          parent,
          {__MODULE__, token, :activity_mount_started, state.opts[:activity_mount].id, self()}
        )

      nil ->
        :ok
    end

    :ok
  end

  defp initial_state(opts) do
    agent = Keyword.fetch!(opts, :agent)
    Code.ensure_loaded!(agent)
    server = Keyword.get(opts, :server) || server_binding(agent)
    Code.ensure_loaded!(server)
    opts = Keyword.merge(server_options(server), opts)
    Spectre.Server.Contracts.validate_configuration!(server)
    Spectre.Server.PermissionDiagnostics.validate_options!(agent, opts)
    {attachment, opts} = Keyword.pop(opts, :managed_attachment)
    {activity, opts} = Keyword.pop(opts, :activity)

    state =
      agent
      |> new_state(server, opts)
      |> Map.put(:activity, activity)
      |> Map.put(:managed_hosted, not is_nil(attachment))
      |> setup_managed_gam(attachment)

    validate_initial_state!(state)
    Map.put(state, :tool_bindings, Tool.bindings!(state))
  end

  @spec setup_managed_gam(map(), Managed.attachment() | nil) :: map()
  defp setup_managed_gam(%{gam: config} = state, attachment) when is_list(config) do
    options =
      config
      |> Keyword.put(:agent, state.agent)
      |> Keyword.put(:identity, state.identity)
      |> Keyword.put(:consumer, state.consumer)
      |> Keyword.put(:runtime, self())
      |> Keyword.put(:runtime_control, state.control)
      |> Keyword.put(:runtime_epoch, state.submission_epoch)
      |> Keyword.put(:managed_attachment, attachment)
      |> Keyword.put(:options, Keyword.drop(state.opts, [:gam, :assigns, :identity]))
      |> Keyword.put(:stack_runtime, Keyword.get(state.opts, :stack_runtime))
      |> Keyword.put(:payload_store, Keyword.get(state.opts, :payload_store))

    case attachment do
      {slot, _proof, _host} ->
        case Registry.lookup(Spectre.Server.Registry, {Managed, slot}) do
          [{pid, _}] -> reattach_managed(state, options, pid, attachment)
          [] -> start_managed(state, options)
        end

      nil ->
        start_managed(state, options)
    end
  end

  defp setup_managed_gam(state, _attachment), do: Map.put(state, :managed_owner, nil)

  @spec reattach_managed(map(), keyword(), pid(), Managed.attachment()) :: map()
  defp reattach_managed(state, options, pid, attachment) do
    case Managed.reattach(pid, attachment, state.control) do
      {:ok, session} ->
        state |> Map.put(:gam_reattached, true) |> bind_managed(pid, session)

      {:error, :managed_domain_closing} ->
        Managed.close(pid)
        start_managed(state, options)

      {:error, {:reset_activation_unknown, generation, session}} ->
        if Session.activation_recorded?(session, generation) do
          Managed.close(pid)
          start_managed(state, options)
        else
          throw({:managed_gam_start_failed, :reset_activation_unknown})
        end

      {:error, reason} ->
        throw({:managed_gam_start_failed, reason})
    end
  catch
    :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] ->
      start_managed(state, options)
  end

  @spec start_managed(map(), keyword()) :: map()
  defp start_managed(%{gam: config} = state, options) do
    case Managed.start_link(options) do
      {:ok, pid} ->
        bind_managed(state, pid, Managed.session(pid))

      {:error, reason} ->
        if Keyword.get(config, :storage, :ephemeral) != :ephemeral and
             storage_decision(state, :startup, reason) == :memory do
          config = Managed.Recovery.memory_options(config)
          opts = state.opts |> Keyword.put(:checkpoint, nil) |> Keyword.put(:gam, config)
          setup_managed_gam(%{state | gam: config, opts: opts}, options[:managed_attachment])
        else
          throw({:managed_gam_start_failed, reason})
        end
    end
  end

  @spec bind_managed(map(), pid(), Session.t()) :: map()
  defp bind_managed(state, pid, session) do
    opts = Session.runtime_options(session, state.opts)
    opts = Keyword.put_new_lazy(opts, :checkpoint, fn -> Managed.runtime_checkpoint(pid) end)
    opts = Keyword.put(opts, :checkpoint_domain, {pid, Managed.info(pid).domain})

    Map.merge(state, %{
      gam: {Managed, [server: pid, control: state.control]},
      managed_owner: pid,
      opts: opts,
      submission_epoch:
        session.generation || session.base_options[:runtime_epoch] || state.submission_epoch,
      session_required: not is_nil(session.generation)
    })
  end

  defp storage_recovered(state, recovery) do
    case state.opts[:checkpoint_domain] do
      {_, current} when current == recovery.domain and not is_nil(recovery.checkpoint) -> state
      _ -> rebind_storage(state, recovery)
    end
  end

  defp rebind_storage(state, recovery) do
    state = rebind_checkpoint(state, recovery)
    notify(state, {:storage_recovered, Map.drop(recovery, [:checkpoint])})
    Checkpoint.save(state)
  end

  defp rebind_checkpoint(state, %{checkpoint: checkpoint}) when checkpoint in [nil, false],
    do: state

  defp rebind_checkpoint(state, %{previous_domain: previous} = recovery) do
    Enum.each(state.activity_mount_current, fn {_activity_mount, pid} ->
      send(pid, {__MODULE__, :activity_mount_storage_recovered, self(), state.control, recovery})
    end)

    pending =
      Map.new(state.pending, fn {id, %{kind: kind} = item} ->
        {id, if(kind == :consent, do: %{item | status: :uncertain}, else: item)}
      end)

    foreground =
      case Map.get(state.pending, state.foreground) do
        %{kind: :consent} -> nil
        _ -> state.foreground
      end

    %{
      state
      | opts: recovered_options(state.opts, recovery),
        checkpoint_revision: nil,
        outbox: Map.new(state.outbox, &block_previous_domain(&1, previous)),
        pending: pending,
        foreground: foreground
    }
  end

  defp recovered_options(opts, recovery) do
    {owner, _previous} = Keyword.fetch!(opts, :checkpoint_domain)

    opts
    |> Keyword.put(:checkpoint, recovery.checkpoint)
    |> Keyword.put(:checkpoint_domain, {owner, recovery.domain})
  end

  defp block_previous_domain({id, entry}, domain) do
    if Map.has_key?(entry, :lifecycle) or governed?(entry.command.kind),
      do: {id, Map.put(entry, :blocked_by, {:domain_reset, domain})},
      else: {id, entry}
  end

  defp storage_decision(state, phase, reason) do
    config =
      case Keyword.get(state.opts, :gam, []) do
        config when is_list(config) -> config
        _ -> []
      end

    case ExGAM.Domain.Recovery.Policy.normalize(config[:recovery_policy]) do
      {:ok, policy} ->
        ExGAM.Domain.Recovery.Policy.recover(
          policy,
          %{domain_ref: config[:domain], phase: phase, reason: reason, last_verified: nil},
          Keyword.get(config, :recovery_timeout, 5_000)
        )

      _ ->
        :wait
    end
  end

  @doc false
  def checkpoint_failed(state, reason) do
    case changed_checkpoint(state) do
      {:ok, recovery} -> {:ok, storage_recovered(state, recovery)}
      :unchanged -> checkpoint_unavailable(state, reason)
    end
  end

  defp changed_checkpoint(state) do
    with {owner, previous} <- state.opts[:checkpoint_domain],
         {:ok, domain, checkpoint} <- Managed.checkpoint_binding(owner),
         true <- domain != previous do
      checkpoint = activity_mount_checkpoint(state.opts[:activity_mount], checkpoint)
      {:ok, %{previous_domain: previous, domain: domain, checkpoint: checkpoint}}
    else
      _ -> :unchanged
    end
  catch
    :exit, _ -> :unchanged
  end

  defp activity_mount_checkpoint(nil, checkpoint), do: checkpoint

  defp activity_mount_checkpoint(activity_mount, checkpoint),
    do: ActivityMounts.checkpoint(checkpoint, activity_mount.id)

  defp checkpoint_unavailable(state, reason) do
    if state.managed_owner && storage_decision(state, :runtime, {:checkpoint, reason}) == :memory do
      :ok = Managed.recover_storage(state.managed_owner, :memory)
      notify(state, {:storage_unavailable, :checkpoint})
      {:ok, %{state | opts: Keyword.put(state.opts, :checkpoint, nil), checkpoint_revision: nil}}
    else
      {:error, reason}
    end
  end

  defp server_options(server) do
    if function_exported?(server, :__spectre_server_options__, 0),
      do: server.__spectre_server_options__(),
      else: []
  end

  defp new_state(agent, server, opts) do
    %{
      agent: agent,
      server: server,
      runtime_pid: self(),
      activity: nil,
      activity_connection: nil,
      identity: Keyword.get(opts, :identity, %{}),
      assigns: Keyword.get(opts, :assigns, %{}),
      private: %{},
      opts: Keyword.delete(opts, :private),
      boot_options: Keyword.delete(opts, :private),
      reset_request: nil,
      session_required: false,
      services: Map.new(Keyword.get(opts, :services, [])),
      consumer: Keyword.get(opts, :consumer),
      gam: Keyword.get(opts, :gam),
      activity_mount_supervisor: nil,
      activity_mount_pids: %{},
      activity_mount_monitors: %{},
      activity_mount_current: %{},
      activity_mount_pid_order: [],
      workers: %{},
      pending: %{},
      pending_timers: %{},
      close_timers: %{},
      foreground: nil,
      current: nil,
      queue: :queue.new(),
      queue_limit: Keyword.get(opts, :queue_limit, 32),
      max_steps: Keyword.get(opts, :max_steps, 32),
      control: make_ref(),
      sequence: 0,
      history: [],
      current_flow: nil,
      current_scope: nil,
      outbox: %{},
      inbox: %{},
      seen_events: %{},
      external_submissions: %{},
      submission_epoch: Keyword.get(opts, :session_generation) || Spectre.Identity.uuid7(),
      seen_event_order: [],
      dead_letters: %{},
      operations: %{},
      memory_dirty: %{},
      released_commands: [],
      checkpoint_revision: nil,
      active_command: nil,
      processing_result: nil,
      startup_owner: Process.get({__MODULE__, :startup_owner})
    }
  end

  defp validate_initial_state!(state) do
    unless is_map(state.identity) and is_map(state.assigns) and
             is_integer(state.queue_limit) and state.queue_limit >= 0 and
             is_integer(state.max_steps) and state.max_steps > 0 do
      raise ArgumentError, "invalid Server identity, assigns or limits"
    end

    validate_activity_limits!(state.opts)
  end

  defp validate_activity_limits!(opts) do
    limit = Keyword.get(opts, :max_activities, :infinity)

    unless limit == :infinity or (is_integer(limit) and limit >= 0),
      do: raise(ArgumentError, "max_activities must be a non-negative integer or :infinity")

    unless Keyword.get(opts, :activity_idle, :notify) in [:notify, :fail, :keep],
      do: raise(ArgumentError, "activity_idle must be :notify, :fail or :keep")
  end

  defp init_application(state) do
    {ctx, dispatch} = context(state, nil)

    result = Failure.capture(fn -> prepare_init(state, ctx, dispatch) end)

    case result do
      {:ok, {:ok, prepared}} ->
        {:ok, prepared |> commit_acquisition() |> confirm_managed()}

      {:ok, {:ok, prepared, action}} ->
        {:ok, prepared |> commit_acquisition() |> confirm_managed(), action}

      {:ok, other} ->
        other

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @spec confirm_managed(map()) :: map()
  defp confirm_managed(%{managed_hosted: true, managed_owner: owner} = state) do
    :ok = Managed.confirm_attachment(owner)
    state
  end

  defp confirm_managed(state), do: state

  defp prepare_init(state, ctx, dispatch) do
    case state.server.init(Keyword.get(state.opts, :init_arg), ctx) do
      {:ok, returned} ->
        {:ok, prepare_acquisition(state, returned, dispatch)}

      {:ok, returned, action} ->
        {:ok, prepare_acquisition(state, returned, dispatch), otp_action(action)}

      :ignore ->
        :ignore

      {:stop, reason} ->
        {:stop, reason}

      other ->
        {:stop, {:invalid_init_return, other}}
    end
  end

  @impl true
  def handle_call({__MODULE__, :activities, opts}, {caller, _}, state) do
    reply = activity_query(state, caller, opts, &{:ok, Activities.list(&1)}, {:ok, []})
    {:reply, reply, state}
  end

  def handle_call({__MODULE__, :activity, target, opts}, {caller, _}, state) do
    reply =
      activity_query(
        state,
        caller,
        opts,
        &Activities.view(&1, target),
        {:error, :unknown_activity}
      )

    {:reply, reply, state}
  end

  def handle_call({__MODULE__, :signal_activity, target, signal, opts}, {caller, _}, state),
    do: request_activity_control(state, caller, target, {:signal, signal}, opts)

  def handle_call({__MODULE__, :cancel_activity, target, opts}, {caller, _}, state),
    do: request_activity_control(state, caller, target, :cancel, opts)

  def handle_call({__MODULE__, :freeze_reset, control}, _from, state) do
    with {_parent, ^control} <- state.opts[:activity_mount_parent],
         nil <- state.reset_request,
         :ok <- Reset.available(state, &governed?/1) do
      {:reply, :ok,
       %{state | reset_request: %{kind: :activity_mount, control: control, deferred: []}}}
    else
      _ -> {:reply, {:error, :reset_busy}, state}
    end
  end

  def handle_call({__MODULE__, :reset, opts}, {caller, _} = from, state) do
    with false <- Keyword.has_key?(state.opts, :activity_mount),
         true <- caller == state.consumer,
         nil <- state.reset_request,
         {:ok, opts} <- Reset.options(opts),
         :ok <- Reset.available(state, &governed?/1),
         {:ok, reset} <- Reset.start(state, from, opts) do
      {:noreply, %{state | reset_request: reset}}
    else
      true -> {:reply, {:error, :reset_through_root_agent}, state}
      false -> {:reply, {:error, :untrusted_reset_transport}, state}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :reset_busy}, state}
    end
  end

  def handle_call(message, _from, %{reset_request: reset} = state)
      when is_map(reset) and message != {__MODULE__, :status},
      do: {:reply, {:error, :reset_busy}, state}

  def handle_call({__MODULE__, :recover_storage, decision}, {caller, _}, state) do
    if caller == state.consumer and decision in [:retry, :memory] do
      result = Managed.recover_storage(state.managed_owner, decision)

      next =
        if result == :ok and decision == :memory,
          do: %{state | opts: Keyword.put(state.opts, :checkpoint, nil), checkpoint_revision: nil},
          else: state

      {:reply, result, next}
    else
      {:reply, {:error, :untrusted_storage_recovery}, state}
    end
  end

  def handle_call({__MODULE__, :gam_view}, {caller, _}, state) do
    {:reply, diagnostic_managed_call(state, :view, [caller]), state}
  end

  def handle_call({__MODULE__, :gam_inspect, opts}, {caller, _}, state) do
    result =
      if caller == state.consumer and not Keyword.has_key?(state.opts, :activity_mount),
        do: diagnostic_managed_call(state, :diagnostics, [opts, caller]),
        else: {:error, :untrusted_audit_transport}

    {:reply, result, state}
  end

  def handle_call({__MODULE__, :diagnostics, mode, opts}, {caller, _}, state) do
    result =
      if caller == state.consumer,
        do: diagnostic_read(state, mode, opts),
        else: {:error, :untrusted_audit_transport}

    {:reply, result, state}
  end

  def handle_call({__MODULE__, :diagnostics_subscribe}, {caller, _}, state) do
    if caller == state.consumer do
      result =
        if Keyword.has_key?(state.opts, :activity_mount),
          do: :ok,
          else: diagnostic_managed_call(state, :subscribe, [caller])

      if result == :ok do
        Enum.each(Map.values(state.activity_mount_current), &subscribe_diagnostics(state, &1))
        {:reply, :ok, %{state | opts: Keyword.put(state.opts, :diagnostics_notifications, true)}}
      else
        {:reply, result, state}
      end
    else
      {:reply, {:error, :untrusted_audit_transport}, state}
    end
  end

  def handle_call({__MODULE__, :revoke}, {caller, _}, state) do
    if caller == state.consumer and not Keyword.has_key?(state.opts, :activity_mount),
      do: {:reply, managed_call(state, :revoke, []), state},
      else: {:reply, {:error, :untrusted_governance_transport}, state}
  end

  def handle_call({__MODULE__, :resolve_duty, ref, kind, opts}, {caller, _}, state) do
    if Keyword.has_key?(state.opts, :activity_mount),
      do: {:reply, {:error, :review_through_root_agent}, state},
      else: {:reply, managed_call(state, :dispose, [ref, kind, opts, caller]), state}
  end

  def handle_call({__MODULE__, :submit, operation, arguments, opts}, {caller, _}, state) do
    with :ok <- authorize_submission(state, caller),
         :ok <- validate_submission(operation, arguments, opts) do
      acquire_submission(state, caller, operation, arguments, opts)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({__MODULE__, :presented, ref}, {caller, _}, state) do
    {:reply, managed_call(state, :presented, [ref, caller]), state}
  end

  def handle_call({__MODULE__, :approval_reply, id, decision}, from, state),
    do: approval_io(state, {:reply, id, decision}, from)

  def handle_call({__MODULE__, :approval_query, operation}, from, state),
    do: approval_io(state, operation, from)

  def handle_call({__MODULE__, :approval_message, %{"type" => type} = message}, from, state)
      when type in ["approval.request", "approval.cancelled"],
      do: approval_io(state, {:message, message}, from)

  def handle_call({__MODULE__, :approval_message, message}, from, state) do
    case managed_call(state, :approval_message, [message]) do
      {:decision, activity_mount, ref, decision, proof} when activity_mount in [nil, :agent] ->
        if valid_decision_target?(Map.get(state.pending, state.foreground), ref),
          do: accept_decision(state, ref, decision, proof),
          else: relay_activity_decision(state, ref, decision, proof, from, :ok)

      {:decision, activity_mount, ref, decision, proof} ->
        case ActivityMounts.lookup(state.activity_mount_supervisor, activity_mount) do
          {:ok, child} ->
            relay_request(state, child, from, {:decision, ref, decision, proof})
            {:noreply, state}

          error ->
            {:reply, error, state}
        end

      result ->
        {:reply, result, state}
    end
  end

  def handle_call({__MODULE__, :decide, activity_mount, ref, decision}, {caller, _} = from, state) do
    if caller == state.consumer and decision in [:confirm, :reject],
      do: dispatch_decision(state, activity_mount, ref, decision, from),
      else: {:reply, {:error, :untrusted_consent_transport}, state}
  end

  def handle_call({__MODULE__, :transport_input, activity_mount, value, opts}, from, state) do
    case ActivityMounts.lookup(state.activity_mount_supervisor, activity_mount) do
      {:ok, child} ->
        start_transport_query(state, child, from, value, opts)
        {:noreply, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({__MODULE__, :relay, token, {:decision, ref, decision, proof}}, _from, state) do
    case Keyword.get(state.opts, :activity_mount_parent) do
      {_parent, ^token} -> accept_decision(state, ref, decision, proof)
      _ -> {:reply, {:error, :untrusted_consent_transport}, state}
    end
  end

  def handle_call({Activities, token, :decision, revision, ref, decision, proof}, _from, state) do
    case state.activity do
      %{token: ^token, revision: ^revision, ready: true, paused: false} ->
        accept_decision(state, ref, decision, proof)

      _ ->
        {:reply, {:error, :superseded}, state}
    end
  end

  def handle_call({__MODULE__, :relay, token, {:input, value, opts, proof}}, _from, state) do
    case Keyword.get(state.opts, :activity_mount_parent) do
      {_parent, ^token} -> accept_relay_input(state, value, opts, proof)
      _ -> {:reply, {:error, :untrusted_consent_transport}, state}
    end
  end

  def handle_call({__MODULE__, :activity_server, id}, _from, state) do
    result =
      case Map.get(state.activity_mount_current, id) do
        nil -> {:error, :unknown_activity_mount}
        pid -> if Process.alive?(pid), do: {:ok, pid}, else: {:error, :activity_mount_restarting}
      end

    {:reply, result, state}
  end

  def handle_call({__MODULE__, :activity_mount_input, id, input, dispatch}, _from, state) do
    if Keyword.has_key?(state.opts, :activity_mount) do
      if Map.has_key?(state.seen_events, "activity_mount:" <> id) do
        {:reply, {:ok, id}, state}
      else
        accept_input(state, Spectre.Input.new(input), dispatch, id, nil)
      end
    else
      {:reply, {:error, :not_a_activity_mount_runtime}, state}
    end
  end

  def handle_call({__MODULE__, :input, value, opts}, {caller, _}, state)
      when is_list(opts) and length(opts) == 2 do
    case Enum.sort(opts) do
      [{:activity, ref}, {:pending, {id, revision} = target}]
      when is_binary(ref) and is_binary(id) and is_integer(revision) and revision > 0 ->
        accept_activity_input(state, caller, ref, target, value)

      _ ->
        {:reply, {:error, :unsupported_input_options}, state}
    end
  end

  def handle_call({__MODULE__, :input, value, opts}, {caller, _}, state) do
    input = Spectre.Input.new(value)

    with :ok <- Spectre.Input.validate(input),
         :ok <- validate_input_options(opts),
         :ok <- validate_pending_target(state, Keyword.get(opts, :pending)) do
      proof = textual_consent_proof(state, input, caller)
      accept_input(state, input, nil, nil, Keyword.get(opts, :pending), proof)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({__MODULE__, :deliver, event_id, tag, result, opts}, from, state) do
    cond do
      Delivery.session(state, tag, opts) != :ok ->
        {:reply, Delivery.session(state, tag, opts), state}

      not is_binary(event_id) or event_id == "" ->
        {:reply, {:error, :invalid_event_id}, state}

      Map.has_key?(state.seen_events, event_id) ->
        {:reply, :ok, state}

      is_nil(Keyword.get(state.opts, :checkpoint)) ->
        {:reply, {:error, :checkpoint_required}, state}

      true ->
        accept_delivery(state, event_id, tag, result, from)
    end
  end

  def handle_call({__MODULE__, :identity}, {caller, _}, state) do
    ref =
      if subject = state.opts[:subject],
        do: Spectre.Server.Ref.new(state.agent, subject, state.opts)

    {:reply, %{agent: state.agent, ref: ref, consumer?: caller == state.consumer}, state}
  end

  def handle_call({__MODULE__, :status}, _from, state) do
    {:reply,
     %{
       assigns: state.assigns,
       busy: not is_nil(state.current),
       pending: Map.values(state.pending),
       queued: :queue.len(state.queue),
       workers: map_size(state.workers),
       dead_letters: state.dead_letters,
       outbox_size: map_size(state.outbox),
       operations: state.operations,
       session: state.submission_epoch,
       resetting: not is_nil(state.reset_request)
     }, state}
  end

  def handle_call({__MODULE__, :cancel, id}, from, %{current: %{id: id}} = state),
    do: handle_call({__MODULE__, :cancel}, from, state)

  def handle_call({__MODULE__, :cancel, _id}, _from, state),
    do: {:reply, {:error, :not_current}, state}

  def handle_call({__MODULE__, :cancel}, _from, state) do
    state = cancel_current(state)
    {:reply, :ok, finish(state)}
  end

  def handle_call(message, from, state), do: delegate_otp(:handle_call, [message, from], state)

  defp activity_query(state, caller, opts, query, fallback) do
    with true <- activity_caller?(state, caller),
         :ok <- ActivityBinding.validate_control_opts(opts),
         :ok <- activity_controls_available(state),
         {:ok, {owner, _}} <- ActivityBinding.query_owner(state) do
      query.(owner)
    else
      false -> {:error, :activity_not_authorized}
      {:ok, nil} -> fallback
      error -> error
    end
  catch
    :exit, _ -> {:error, :activity_owner_unavailable}
  end

  defp activity_caller?(state, caller),
    do:
      is_nil(state.activity) and not Keyword.has_key?(state.opts, :activity_mount) and
        (caller == state.consumer or caller in Keyword.get(state.opts, :submitters, []))

  defp activity_controls_available(%{reset_request: nil}), do: :ok
  defp activity_controls_available(_state), do: {:error, :reset_busy}

  defp request_activity_control(state, caller, target, action, opts) do
    with :ok <- ActivityBinding.validate_signal(action),
         :ok <- Checkpoint.validate_value(action),
         {:ok, request} <-
           activity_query(
             state,
             caller,
             opts,
             &submit_activity_control(&1, target, action, opts),
             {:error, :unknown_activity}
           ) do
      {:reply, {:ok, request}, state}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp accept_activity_input(state, caller, ref, target, value) do
    input = Spectre.Input.new(value)

    with true <- activity_caller?(state, caller),
         :ok <- activity_controls_available(state),
         :ok <- Spectre.Input.validate(input),
         {:ok, {owner, _}} <- ActivityBinding.query_owner(state),
         :ok <- Activities.input(owner, {ref, target}, %{input | raw: nil}) do
      {:reply, {:ok, Spectre.Identity.uuid7()}, state}
    else
      {:error, _} = error -> {:reply, error, state}
      {:ok, nil} -> {:reply, {:error, :stale_pending}, state}
      false -> {:reply, {:error, :activity_input_not_authorized}, state}
    end
  end

  defp submit_activity_control(owner, target, action, opts) do
    with {:ok, %{ref: ref, revision: revision}} <- Activities.view(owner, target) do
      id = Spectre.Identity.uuid7()

      :ok =
        Activities.submit(owner, ref, id, action, Keyword.put_new(opts, :if_revision, revision))

      {:ok, id}
    end
  end

  @spec authorize_submission(map(), pid()) :: :ok | {:error, atom()}
  defp authorize_submission(state, caller) do
    cond do
      Keyword.has_key?(state.opts, :activity_mount) ->
        {:error, :submit_through_root_agent}

      caller != state.consumer and caller not in Keyword.get(state.opts, :submitters, []) ->
        {:error, :untrusted_submitter}

      true ->
        :ok
    end
  end

  @spec validate_submission(term(), term(), term()) :: :ok | {:error, term()}
  defp validate_submission(operation, arguments, opts) when is_list(opts) do
    if Keyword.keyword?(opts) and Keyword.keys(opts) -- [:on_result, :confirmation, :key] == [] and
         length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))) do
      command = %Command{kind: :propose, args: [operation, arguments], opts: opts}

      with :ok <- submission_key(Keyword.get(opts, :key)),
           :ok <- Command.validate(command),
           do: Checkpoint.validate_value({operation, arguments, opts})
    else
      {:error, :invalid_submission_options}
    end
  end

  defp validate_submission(_, _, _), do: {:error, :invalid_submission_options}

  @spec submission_key(term()) :: :ok | {:error, :invalid_submission_key}
  defp submission_key(nil), do: :ok
  defp submission_key(key) when is_binary(key) and byte_size(key) in 1..256, do: :ok
  defp submission_key(_), do: {:error, :invalid_submission_key}

  @spec acquire_submission(map(), pid(), term(), map(), keyword()) :: tuple()
  defp acquire_submission(state, caller, operation, arguments, opts) do
    key = Keyword.get(opts, :key)

    fingerprint =
      ExGAM.Canonical.Value.digest!({operation, arguments, Keyword.delete(opts, :key)})

    case Map.get(state.external_submissions, key) do
      %{id: id, fingerprint: ^fingerprint} ->
        {:reply, {:ok, id}, state}

      %{} ->
        {:reply, {:error, :submission_key_conflict}, state}

      nil ->
        prepare_submission(state, caller, operation, arguments, opts, key, fingerprint)
    end
  end

  @spec prepare_submission(map(), pid(), term(), map(), keyword(), binary() | nil, binary()) ::
          tuple()
  defp prepare_submission(state, caller, operation, arguments, opts, key, fingerprint) do
    cond do
      not is_nil(state.current) ->
        {:reply, {:error, :busy}, state}

      map_size(state.outbox) >= max(1, state.queue_limit) ->
        {:reply, {:error, :busy}, state}

      not is_nil(key) and map_size(state.external_submissions) >= 4096 ->
        {:reply, {:error, :submission_key_capacity_reached}, state}

      true ->
        commit_submission(state, caller, operation, arguments, opts, key, fingerprint)
    end
  end

  @spec commit_submission(map(), pid(), term(), map(), keyword(), binary() | nil, binary()) ::
          tuple()
  defp commit_submission(state, caller, operation, arguments, opts, key, fingerprint) do
    {ctx, dispatch} = context(state, nil)

    provenance = %{
      source: :external_actor,
      submitter_ref: ExGAM.Canonical.Value.digest!({state.submission_epoch, inspect(caller)})
    }

    opts =
      opts
      |> Keyword.delete(:key)
      |> Keyword.put_new(:on_result, :submission)

    returned = Spectre.Server.propose(ctx, operation, arguments, opts)

    case Failure.capture(fn -> prepare_acquisition(state, returned, dispatch) end) do
      {:ok, {:prepared, next, [{id, entry} | remaining]}} ->
        command = %{
          entry.command
          | opts: Keyword.put(entry.command.opts, :external_submission, provenance)
        }

        entry = %{entry | command: command}
        next = %{next | outbox: Map.put(next.outbox, id, entry)}

        submissions =
          if is_nil(key),
            do: next.external_submissions,
            else: Map.put(next.external_submissions, key, %{id: id, fingerprint: fingerprint})

        prepared =
          {:prepared, %{next | external_submissions: submissions}, [{id, entry} | remaining]}

        {:reply, {:ok, id}, prepared |> commit_acquisition() |> finish()}

      {:error, reason} ->
        {:reply, {:error, {:submission_rejected, Tool.bounded(reason)}}, state}
    end
  end

  @impl true
  def handle_cast(
        {__MODULE__, :resume_reset, control},
        %{reset_request: %{kind: :activity_mount, control: control}} = state
      ),
      do: {:noreply, resume_reset_messages(state)}

  def handle_cast(message, %{reset_request: reset} = state) when is_map(reset),
    do: {:noreply, defer_reset(state, {:cast, message})}

  def handle_cast(message, state), do: delegate_otp(:handle_cast, [message], state)

  defp approval_event(state, event) do
    {ctx, dispatch} = context(state, nil)

    returned =
      if function_exported?(state.server, :handle_approval_inbox, 2),
        do: state.server.handle_approval_inbox(event, ctx),
        else: :default

    case returned do
      :default ->
        :default

      %Context{} = returned ->
        validate_context!(returned, dispatch)
        validate_approval_policy!(event, returned, state)

        if returned.commands == [] and returned.assigns == state.assigns,
          do: {:private, returned.private},
          else: prepare_acquisition(state, returned, dispatch)

      _ ->
        raise ArgumentError, "invalid handle_approval_inbox return"
    end
  end

  defp validate_approval_policy!(%{event: :storage_error}, returned, state) do
    if returned.commands != [] or returned.assigns != state.assigns,
      do: raise(ArgumentError, "storage error policy may update private state only")
  end

  defp validate_approval_policy!(_, _, _), do: :ok

  defp approval_io(state, operation, from) do
    case managed_call(state, :approval_io, [operation, from]) do
      :ok -> {:noreply, state}
      error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_continue(value, %{reset_request: reset} = state) when is_map(reset),
    do: {:noreply, defer_reset(state, {:continue, value})}

  def handle_continue({__MODULE__, value}, state),
    do: delegate_otp(:handle_continue, [value], state)

  @impl true
  def handle_info(
        {__MODULE__, control, :reset_activating, token, owner, generation},
        %{control: control, reset_request: %{token: token} = reset} = state
      ) do
    case Managed.mark_reset_activating(state.managed_owner, generation) do
      :ok ->
        send(reset.pid, {token, :activate})
        {:noreply, %{state | reset_request: %{reset | phase: :activating, owner: owner}}}

      {:error, _} = error ->
        failed_reset(state, error)
    end
  end

  def handle_info(
        {__MODULE__, control, :reset_ready, token, result},
        %{control: control, reset_request: %{token: token}} = state
      ) do
    case result do
      {:ok, owner, session} -> complete_reset(state, owner, session)
      {:error, {:session_activation_unknown, _}} = error -> stop_reset(state, error)
      {:error, _} = error -> failed_reset(state, error)
    end
  end

  def handle_info(
        {__MODULE__, control, :reset_timeout, token},
        %{control: control, reset_request: %{token: token}} = state
      ),
      do: failed_reset(state, {:error, :reset_timeout})

  def handle_info(
        {:DOWN, monitor, :process, _pid, reason},
        %{reset_request: %{monitor: monitor}} = state
      ),
      do: failed_reset(state, {:error, {:reset_worker_down, reason}})

  def handle_info(
        {:DOWN, monitor, :process, owner, :normal},
        %{startup_owner: {owner, monitor}} = state
      ),
      do: {:noreply, %{state | startup_owner: nil}}

  def handle_info(
        {:DOWN, monitor, :process, owner, reason},
        %{startup_owner: {owner, monitor}} = state
      ),
      do: {:stop, reason, state}

  def handle_info({:EXIT, owner, :normal}, %{startup_owner: {owner, monitor}} = state) do
    Process.demonitor(monitor, [:flush])
    {:noreply, %{state | startup_owner: nil}}
  end

  def handle_info({:EXIT, owner, reason}, %{startup_owner: {owner, _}} = state),
    do: {:stop, reason, state}

  def handle_info({:EXIT, owner, reason}, %{managed_owner: owner} = state),
    do: {:stop, {:managed_owner_stopped, reason}, state}

  def handle_info({:EXIT, owner, reason}, %{activity_mount_supervisor: owner} = state),
    do: {:stop, {:activity_mount_supervisor_stopped, reason}, state}

  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  def handle_info(message, %{reset_request: reset} = state) when is_map(reset),
    do: {:noreply, defer_reset(state, {:info, message})}

  def handle_info({__MODULE__, control, :reset_continue, value}, %{control: control} = state),
    do: handle_continue(value, state)

  def handle_info(
        {__MODULE__, control, :activity_coordinator_down, owner},
        %{control: control, activity_connection: {owner, _generation}} = state
      ) do
    notify(state, {:activities_unavailable, :coordinator_stopped})
    {:noreply, ActivityBinding.connect(state, :existing)}
  end

  def handle_info(
        {__MODULE__, control, :gam_storage_recovered, recovery},
        %{control: control} = state
      ) do
    {generation, recovery} = Map.pop(recovery, :activity_generation)
    state = storage_recovered(state, recovery)

    state =
      if is_reference(generation) and match?({:error, _}, state.activity_connection),
        do: ActivityBinding.connect(state, :existing),
        else: state

    case state.activity_connection do
      {owner, _} when is_pid(owner) and is_reference(generation) ->
        Activities.resume_delivery(owner, control, generation)
        {:noreply, %{state | activity_connection: {owner, generation}}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({__MODULE__, :activity_mount_storage_recovered, parent, token, recovery}, state) do
    if state.opts[:activity_mount_parent] == {parent, token} do
      recovery = %{
        recovery
        | checkpoint:
            ActivityMounts.checkpoint(recovery.checkpoint, state.opts[:activity_mount].id)
      }

      {:noreply, storage_recovered(state, recovery)}
    else
      {:noreply, state}
    end
  end

  def handle_info({__MODULE__, control, :approval_event, event}, %{control: control} = state) do
    case Failure.capture(fn -> approval_event(state, event) end) do
      {:ok, :default} ->
        {:noreply, state}

      {:ok, {:private, private}} ->
        {:noreply, %{state | private: private}}

      {:ok, prepared} ->
        {:noreply, commit_acquisition(prepared) |> finish()}

      {:error, reason} ->
        notify(state, {:approval_callback_error, reason})
        {:noreply, state}
    end
  end

  def handle_info(
        {__MODULE__, token, :decision_ready, {caller, _} = from, child, ref, decision,
         {:ok, pending}},
        %{control: token} = state
      ) do
    with true <- valid_decision_target?(pending, ref),
         {:ok, proof} <- managed_call(state, :authorize_decision, [ref, decision, caller]) do
      relay_request(state, child, from, {:decision, ref, decision, proof})
    else
      false -> GenServer.reply(from, {:error, :stale_presentation})
      {:error, _} = error -> GenServer.reply(from, error)
    end

    {:noreply, state}
  end

  def handle_info(
        {__MODULE__, token, :decision_ready, from, _child, _ref, _decision, {:error, reason}},
        %{control: token} = state
      ) do
    GenServer.reply(from, {:error, {:activity_mount_unavailable, reason}})
    {:noreply, state}
  end

  def handle_info(
        {__MODULE__, token, :transport_ready, {caller, _} = from, child, value, opts,
         {:ok, pending}},
        %{control: token} = state
      ) do
    proof_state = %{
      state
      | pending: if(pending, do: %{pending.id => pending}, else: %{}),
        foreground: if(pending, do: pending.id)
    }

    proof = textual_consent_proof(proof_state, Spectre.Input.new(value), caller)
    relay_request(state, child, from, {:input, value, opts, proof})
    {:noreply, state}
  end

  def handle_info(
        {__MODULE__, token, :transport_ready, from, _child, _value, _opts, {:error, reason}},
        %{control: token} = state
      ) do
    GenServer.reply(from, {:error, {:activity_mount_unavailable, reason}})
    {:noreply, state}
  end

  def handle_info({__MODULE__, ref, :close_pending}, state) do
    case Map.pop(state.close_timers, ref) do
      {nil, _} ->
        {:noreply, state}

      {entry, timers} ->
        state = %{state | close_timers: timers}
        {:noreply, timed_close(state, entry) |> finish()}
    end
  end

  def handle_info({__MODULE__, ref, :expire_pending, id}, state) do
    case Map.pop(state.pending_timers, ref) do
      {nil, _} ->
        {:noreply, state}

      {entry, timers} ->
        state = %{state | pending_timers: timers}
        {:noreply, expire_pending(state, id, entry.revision) |> finish()}
    end
  end

  def handle_info({__MODULE__, control, :recover}, %{control: control} = state) do
    {:noreply, recover(state) |> finish()}
  end

  def handle_info({__MODULE__, control, :pump}, %{control: control} = state) do
    {:noreply, pump(state)}
  end

  def handle_info(
        {Activities, control, :lifecycle, coordinator, id, identity, {:output, _} = event},
        %{control: control} = state
      ) do
    state =
      case {identity, event} do
        {%{type: {:mount, _}}, {:output, output}} ->
          mount_output(state, identity, output)

        _ ->
          if activity_output_consumer_ready?(state.consumer),
            do: notify(state, {:activity, identity, event})

          state
      end

    Activities.acknowledge(coordinator, control, id)
    {:noreply, state}
  end

  def handle_info(
        {Activities, control, :lifecycle, coordinator, id, identity, event},
        %{control: control} = state
      ) do
    state =
      if Map.has_key?(state.seen_events, id) do
        state
      else
        notify(state, {:activity, identity, event})

        state
        |> Inbox.mark_seen(id)
        |> conversation(:handle_activity, [identity, event], nil)
        |> finish()
      end

    Activities.acknowledge(coordinator, control, id)
    {:noreply, state}
  end

  def handle_info(
        {Activities, token, :activate, ref},
        %{activity: %{token: token, ref: ref, ready: false} = activity} = state
      ) do
    state = %{state | activity: %{activity | ready: true}}

    if function_exported?(state.server, :handle_start, 2),
      do: {:noreply, conversation(state, :handle_start, [activity.args], nil) |> finish()},
      else: {:noreply, state}
  end

  def handle_info(
        {Activities, token, :pause, revision},
        %{activity: %{token: token, revision: revision} = activity} = state
      ),
      do: {:noreply, %{state | activity: %{activity | paused: true}}}

  # A recovered coordinator can replay a committed revision fence.
  def handle_info(
        {Activities, token, :signal, revision, {:revise, _}},
        %{activity: %{token: token, revision: revision, paused: false}} = state
      ),
      do: {:noreply, state}

  def handle_info(
        {Activities, token, :signal, revision, signal},
        %{activity: %{token: token, ready: true, revision: current}} = state
      )
      when revision >= current do
    state = resume_activity(state, revision)

    if function_exported?(state.server, :handle_signal, 2),
      do: {:noreply, conversation(state, :handle_signal, [signal], nil) |> finish()},
      else: {:noreply, state}
  end

  def handle_info(
        {Activities, token, :cancel, revision},
        %{activity: %{token: token, revision: current}} = state
      )
      when revision >= current do
    state = resume_activity(state, revision)
    {:stop, :normal, state}
  end

  def handle_info(
        {Activities, token, :child_lifecycle, _identity, _event} = message,
        %{activity: %{token: token, paused: true}} = state
      ),
      do: {:noreply, defer_activity(state, message)}

  def handle_info(
        {Activities, token, :child_lifecycle, %{event_id: id} = identity, event},
        %{activity: %{token: token, ready: true}} = state
      ) do
    state = conversation(state, :handle_activity, [identity, event], nil)
    ActivityBinding.report(state, {:child_ack, id})
    {:noreply, finish(state)}
  end

  def handle_info(
        {Activities, token, :reply_input, revision, target, input},
        %{activity: %{token: token, revision: revision, ready: true, paused: false}} = state
      ) do
    case InputWait.find(state.pending, target) do
      %{id: id} -> {:noreply, resolve_input_wait(state, id, input, nil) |> finish()}
      nil -> {:noreply, state}
    end
  end

  def handle_info(
        {Activities, token, :rebind, ref, owner},
        %{activity: %{ref: ref, token: token} = activity} = state
      ) do
    state = %{state | activity: %{activity | owner: owner}}

    for %{input_wait: wait} <- Map.values(state.pending) do
      ActivityBinding.report(state, {:waiting_input, activity.revision, wait})
    end

    {:noreply, state}
  end

  def handle_info(
        {Activities, old, :storage_generation, ref, token},
        %{activity: %{ref: ref, token: old} = activity} = state
      ) do
    case Managed.register_activity(activity.managed, token, ref) do
      :ok ->
        {:noreply,
         %{
           state
           | activity: %{activity | token: token},
             gam: {Managed, [server: activity.managed, control: token]}
         }}

      {:error, reason} ->
        {:stop, reason, state}
    end
  end

  def handle_info({Activities, token, :stop}, %{activity: %{token: token}} = state),
    do: {:stop, :normal, state}

  def handle_info({Activities, _, :lifecycle, _, _, _, _}, state), do: {:noreply, state}
  def handle_info({Activities, _, :reply_input, _, _, _}, state), do: {:noreply, state}
  def handle_info({Activities, _, _, _}, state), do: {:noreply, state}
  def handle_info({Activities, _, _, _, _}, state), do: {:noreply, state}

  def handle_info(
        {__MODULE__, ref, :result, _result} = message,
        %{activity: %{paused: true}} = state
      )
      when is_map_key(state.workers, ref) do
    worker = state.workers[ref]
    if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
    cancel_timer(worker.timer)
    state = put_in(state.workers[ref], %{worker | timer: nil, monitor: nil})

    {:noreply, defer_activity(state, message)}
  end

  def handle_info({__MODULE__, ref, :timeout} = message, %{activity: %{paused: true}} = state)
      when is_map_key(state.workers, ref), do: {:noreply, defer_activity(state, message)}

  def handle_info({__MODULE__, ref, :result, result}, state) do
    case Map.pop(state.workers, ref) do
      {nil, _} ->
        {:noreply, state}

      {worker, workers} ->
        if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
        cancel_timer(worker.timer)
        state = %{state | workers: workers}
        {:noreply, receive_result(state, worker, result) |> finish()}
    end
  end

  def handle_info({__MODULE__, ref, :timeout}, state) do
    case Map.pop(state.workers, ref) do
      {nil, _} ->
        {:noreply, state}

      {worker, workers} ->
        state = %{state | workers: workers}
        {:noreply, timeout_worker(state, ref, worker) |> finish()}
    end
  end

  def handle_info(
        {:DOWN, monitor, :process, _pid, reason},
        %{activity_mount_monitors: monitors} = state
      )
      when is_map_key(monitors, monitor) do
    {identity, monitors} = Map.pop(monitors, monitor)
    state = %{state | activity_mount_monitors: monitors}

    event =
      case reason do
        :normal -> {:completed, nil}
        :killed -> {:failed, :killed}
        :shutdown -> {:failed, :shutdown}
        _ -> {:failed, :activity_crashed}
      end

    identity = Map.put(identity, :status, elem(event, 0))
    notify(state, {:activity, identity, event})
    {:noreply, conversation(state, :handle_activity, [identity, event], nil) |> finish()}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason} = message, state) do
    case Enum.find(state.workers, fn {_ref, worker} -> worker.monitor == monitor end) do
      nil ->
        delegate_otp(:handle_info, [message], state)

      {_ref, _worker} when is_map(state.activity) and state.activity.paused ->
        {:noreply, defer_activity(state, message)}

      {ref, worker} ->
        cancel_timer(worker.timer)
        state = %{state | workers: Map.delete(state.workers, ref)}

        state =
          if governed?(worker.kind),
            do: uncertain_governed(state, ref, worker, {:worker_exit, reason}),
            else: receive_result(state, worker, tool_failure(worker, {:worker_exit, reason}))

        {:noreply, finish(state)}
    end
  end

  def handle_info(
        {__MODULE__, token, :activity_mount_started, id, pid},
        %{control: token} = state
      ) do
    if Keyword.get(state.opts, :diagnostics_notifications, false),
      do: subscribe_diagnostics(state, pid)

    current = Map.put(state.activity_mount_current, id, pid)
    order = Enum.take([pid | state.activity_mount_pid_order], 256)
    retained = Enum.uniq(Map.values(current) ++ order)

    identity = %{
      type: {:mount, id},
      key: id,
      ref: nil,
      revision: 0,
      parent: nil,
      status: :running
    }

    {identity, monitors} =
      if is_nil(state.managed_owner) do
        identity = %{identity | ref: Spectre.Identity.uuid7()}
        {identity, Map.put(state.activity_mount_monitors, Process.monitor(pid), identity)}
      else
        {identity, state.activity_mount_monitors}
      end

    pids = state.activity_mount_pids |> Map.put(pid, identity) |> Map.take(retained)

    {:noreply,
     %{
       state
       | activity_mount_current: current,
         activity_mount_pids: pids,
         activity_mount_monitors: monitors,
         activity_mount_pid_order: order
     }}
  end

  def handle_info({__MODULE__, :diagnostics_subscribe, parent, token}, state) do
    if Keyword.get(state.opts, :activity_mount_parent) == {parent, token} do
      Enum.each(Map.values(state.activity_mount_current), &subscribe_diagnostics(state, &1))
      state = %{state | opts: Keyword.put(state.opts, :diagnostics_notifications, true)}
      Spectre.Server.Diagnostics.changed(state, state.checkpoint_revision)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({Spectre.Server, child, event} = message, state) do
    case Map.fetch(state.activity_mount_pids, child) do
      {:ok, %{key: id} = registered} ->
        {identity, output} =
          case event do
            {:activity_output, %{key: ^id} = identity, output} -> {identity, output}
            _ -> {registered, event}
          end

        {:noreply, mount_output(state, identity, output)}

      :error ->
        if state.session_required and is_pid(child) and node(child) == node() and
             not Process.alive?(child),
           do: {:noreply, state},
           else: delegate_otp(:handle_info, [message], state)
    end
  end

  def handle_info(
        {__MODULE__, session, :activity_mount_event, child, event},
        %{submission_epoch: session} = state
      ),
      do: handle_info({Spectre.Server, child, event}, state)

  # Unknown messages in this reserved envelope cannot complete an operation.
  def handle_info(message, state)
      when is_tuple(message) and tuple_size(message) > 0 and elem(message, 0) == __MODULE__,
      do: {:noreply, state}

  def handle_info(message, state), do: delegate_otp(:handle_info, [message], state)

  defp defer_activity(state, message),
    do: update_in(state.activity.deferred, &[message | &1])

  defp finish_activity(state, result) do
    if state.activity.finishing or ActivityBinding.finish(state, result) == :superseded do
      state
    else
      send(self(), {Activities, state.activity.token, :stop})
      put_in(state.activity.finishing, true)
    end
  end

  defp resume_activity(%{activity: activity} = state, revision) do
    Enum.each(Enum.reverse(activity.deferred), &send(self(), &1))
    state = %{state | activity: %{activity | paused: false, deferred: []}}

    if revision == activity.revision do
      state
    else
      state = retire_activity_pending(state)
      %{state | activity: %{state.activity | revision: revision, steps: 0, idle_notified: false}}
    end
  end

  defp retire_activity_pending(state) do
    {waits, workers} = Enum.split_with(state.workers, fn {_, w} -> w.kind == :await_reply end)
    Enum.each(waits, fn {_, worker} -> cancel_timer(worker.timer) end)
    outbox = Map.drop(state.outbox, Enum.map(waits, fn {_, worker} -> worker.command_id end))

    Enum.reduce(Map.keys(state.pending), %{state | workers: Map.new(workers), outbox: outbox}, fn
      id, state -> delete_pending(state, id)
    end)
  end

  @spec defer_reset(map(), tuple()) :: map()
  defp defer_reset(state, message),
    do: update_in(state.reset_request.deferred, &[message | &1])

  @spec resume_reset_messages(map()) :: map()
  defp resume_reset_messages(state) do
    Enum.each(Enum.reverse(state.reset_request.deferred), fn
      {:info, message} -> send(self(), message)
      {:cast, message} -> GenServer.cast(self(), message)
      {:continue, value} -> send(self(), {__MODULE__, state.control, :reset_continue, value})
    end)

    %{state | reset_request: nil}
  end

  @spec failed_reset(map(), {:error, term()}) :: tuple()
  defp failed_reset(%{reset_request: %{phase: :activating}} = state, error),
    do: stop_reset(state, error)

  defp failed_reset(state, error), do: abort_reset(state, error)

  @spec abort_reset(map(), {:error, term()}) :: {:noreply, map()}
  defp abort_reset(state, error) do
    Reset.finish(state.reset_request, :abort)
    Reset.resume(state)
    GenServer.reply(state.reset_request.from, error)
    {:noreply, resume_reset_messages(state)}
  end

  @spec stop_reset(map(), {:error, term()}) :: {:stop, term(), map()}
  defp stop_reset(state, error) do
    Reset.finish(state.reset_request, :abort)
    GenServer.reply(state.reset_request.from, error)
    {:stop, {:reset_failed, elem(error, 1)}, %{state | reset_request: nil}}
  end

  @spec complete_reset(map(), pid(), Session.t()) :: tuple()
  defp complete_reset(state, owner, session) do
    if state.managed_hosted, do: Managed.close(state.managed_owner)
    :ok = Managed.adopt_reset(owner, session)
    Process.link(owner)
    Reset.finish(state.reset_request, :adopted)

    Enum.each(state.workers, fn {_ref, worker} ->
      if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
      if worker[:reply_to], do: GenServer.reply(worker.reply_to, {:error, :session_reset})
    end)

    terminate(:reset, state)

    fresh =
      state.agent
      |> new_state(state.server, state.boot_options)
      |> Map.put(:control, state.reset_request.control)
      |> Map.put(:managed_hosted, state.managed_hosted)
      |> bind_managed(owner, session)
      |> then(&Map.put(&1, :tool_bindings, Tool.bindings!(&1)))

    result =
      Failure.capture(fn ->
        with {:ok, fresh} <- start_activity_mounts(fresh), do: init_application(fresh)
      end)

    case result do
      {:ok, {:ok, fresh}} ->
        finish_reset(state, fresh)

      {:ok, {:ok, fresh, action}} ->
        finish_reset(state, fresh, action)

      failure ->
        GenServer.reply(
          state.reset_request.from,
          {:error, {:reset_initialization_failed, failure}}
        )

        {:stop, {:reset_initialization_failed, failure}, fresh}
    end
  end

  @spec finish_reset(map(), map(), term()) :: {:noreply, map(), term()}
  defp finish_reset(previous, fresh, action \\ :hibernate) do
    notify(
      fresh,
      {:reset,
       %{
         session: fresh.submission_epoch,
         previous_domain: previous.opts[:checkpoint_domain] |> elem(1),
         domain: elem(fresh.opts[:checkpoint_domain], 1)
       }}
    )

    GenServer.reply(previous.reset_request.from, :ok)
    {:noreply, finish(fresh), action}
  end

  @impl true
  def terminate(reason, state) do
    ActivityMounts.stop(state.activity_mount_supervisor)

    Enum.each(state.pending_timers, fn {_ref, entry} -> cancel_timer(entry.timer) end)
    Enum.each(state.close_timers, fn {_ref, entry} -> cancel_timer(entry.timer) end)

    Enum.each(state.workers, fn {_ref, worker} ->
      if worker.pid && not governed?(worker.kind), do: Process.exit(worker.pid, :kill)
      cancel_timer(worker.timer)
    end)

    if close_managed?(state, reason),
      do: Managed.close(state.managed_owner)

    {ctx, _} = context(state, nil)
    state.server.terminate(reason, ctx)
  end

  @spec close_managed?(map(), term()) :: boolean()
  defp close_managed?(state, reason) do
    is_pid(state.managed_owner) and Process.alive?(state.managed_owner) and
      (not state.managed_hosted or reason in [:normal, :reset, :shutdown] or
         match?({:shutdown, _}, reason))
  end

  @impl true
  def code_change(old_vsn, state, extra) do
    {ctx, dispatch} = context(state, nil)

    upgraded =
      state
      |> Map.put(:tool_bindings, Tool.bindings!(state))
      |> Checkpoint.refresh_fingerprint()

    with :ok <- Checkpoint.validate_hot_upgrade(state, upgraded),
         {:ok, returned} <- state.server.code_change(old_vsn, ctx, extra) do
      validate_context!(returned, dispatch)
      if returned.commands != [], do: raise(ArgumentError, "code_change cannot start commands")
      Spectre.Server.Contracts.validate_assigns!(state.server, returned.assigns)
      Spectre.Server.Contracts.validate_retained!(state.server, state)
      upgraded = Tool.validate_persisted!(%{upgraded | assigns: returned.assigns})
      validate_tool_state!(upgraded)
      {:ok, upgraded}
    end
  end

  @impl true
  def format_status(status) do
    state = status.state

    safe = %{
      server: state.server,
      agent: state.agent,
      busy: not is_nil(state.current),
      pending_count: map_size(state.pending),
      worker_count: map_size(state.workers)
    }

    state.server.format_status(%{status | state: safe})
  end

  defp timeout_worker(state, ref, worker) do
    if governed?(worker.kind) do
      worker = worker |> Map.put(:timer, nil) |> Map.put(:detached, true)
      state = %{state | workers: Map.put(state.workers, ref, worker)}
      uncertain_governed(state, ref, worker, :timeout)
    else
      if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
      if worker.pid, do: Process.exit(worker.pid, :kill)
      receive_result(state, worker, tool_failure(worker, :timeout))
    end
  end

  defp accept_delivery(state, event_id, tag, result, from) do
    case Delivery.validate(state, tag, result) do
      :ok -> accept_valid_delivery(state, event_id, tag, result, from)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp accept_valid_delivery(state, event_id, {:command, id} = tag, result, from) do
    if Map.has_key?(state.seen_events, id),
      do: {:reply, :ok, state},
      else: dispatch_delivery(state, event_id, tag, result, from)
  end

  defp accept_valid_delivery(state, event_id, tag, result, from),
    do: dispatch_delivery(state, event_id, tag, result, from)

  defp dispatch_delivery(state, event_id, tag, {:governed_ref, reference}, from) do
    state =
      worker(
        state,
        :resolve_delivery,
        nil,
        nil,
        [],
        fn ->
          resolve_delivery_reference(state, tag, reference)
        end,
        reply_to: from,
        delivery_tag: tag,
        external_event_id: event_id
      )

    {:noreply, state}
  end

  defp dispatch_delivery(state, event_id, tag, result, _from) do
    case delivery_worker(state, tag) do
      {:ok, worker} ->
        state = retire_delivered_worker(state, worker)
        {:reply, :ok, receive_result(state, worker, result, event_id) |> finish()}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp resolve_delivery_reference(state, _tag, reference),
    do: bridge(state, :resolve_result, [reference, service_context(state, nil), []])

  defp accept_input(state, input, dispatch, invocation, target, proof \\ nil) do
    queued? = not :queue.is_empty(state.queue)
    busy? = not is_nil(state.current) or resolving_pending?(state)
    waiting? = busy? or queued?

    if waiting? and :queue.len(state.queue) >= state.queue_limit do
      {:reply, {:error, :busy}, state}
    else
      event =
        input_event(state, input, dispatch, invocation)
        |> target_input(target)
        |> Map.put(:consent_proof, proof)
        |> Map.put(
          :consent_source_digest,
          consent_source_digest(proof, input.text)
        )

      acquire_input_event(state, event, invocation, waiting?, queued? and not busy?)
    end
  end

  defp target_input(event, pending), do: Map.put(event, :target_pending, pending)

  defp acquire_input_event(state, event, invocation, waiting?, pump?) do
    case bind_consent_event(state, event) do
      :ok ->
        state = %{state | sequence: state.sequence + 1}

        state =
          if invocation, do: Inbox.mark_seen(state, "activity_mount:" <> invocation), else: state

        state =
          if waiting?,
            do: %{state | queue: :queue.in(event, state.queue)},
            else: begin_input(state, event)

        if pump?, do: send(self(), {__MODULE__, state.control, :pump})
        {:reply, {:ok, event.id}, Checkpoint.save(state)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp bind_consent_event(%{managed_hosted: true} = state, %{id: id, consent_proof: proof})
       when is_binary(proof),
       do: managed_call(state, :bind_consent_event, [proof, id])

  defp bind_consent_event(_state, _event), do: :ok

  defp consent_source_digest(nil, _text), do: nil

  defp consent_source_digest(_proof, text),
    do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  @spec managed_call(map(), atom(), list()) :: term()
  defp managed_call(%{gam: {Managed, config}}, function, args),
    do: apply(Managed, function, [Keyword.fetch!(config, :server) | args])

  defp managed_call(_state, _function, _args), do: {:error, :managed_gam_not_configured}

  @spec diagnostic_managed_call(map(), atom(), list()) :: term()
  defp diagnostic_managed_call(state, function, args) do
    managed_call(state, function, args)
  catch
    :exit, _ -> {:error, :diagnostic_source_unavailable}
  end

  @spec subscribe_diagnostics(map(), pid()) :: :ok
  defp subscribe_diagnostics(state, pid) do
    send(pid, {__MODULE__, :diagnostics_subscribe, self(), state.control})
    :ok
  end

  @spec diagnostic_read(map(), term(), term()) :: {:ok, map()} | {:error, term()}
  defp diagnostic_read(state, mode, opts) do
    with true <- is_list(opts) and Keyword.keyword?(opts),
         true <- Enum.all?(Keyword.keys(opts), &(&1 in [:activity_mount, :limit, :cursor])),
         true <- mode != :operational or not Keyword.has_key?(opts, :cursor),
         true <- length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))),
         {:ok, snapshot} <- diagnostic_snapshot(state, mode, opts) do
      diagnostic_correlate(state, mode, opts, snapshot)
    else
      false -> {:error, :invalid_diagnostic_options}
      {:error, _} = error -> error
    end
  catch
    :exit, _ -> {:error, :diagnostic_source_unavailable}
  end

  @spec diagnostic_snapshot(map(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  defp diagnostic_snapshot(state, mode, opts) do
    local_opts = Keyword.take(opts, [:limit])

    case Keyword.get(opts, :activity_mount) do
      nil ->
        diagnostic_local(state, mode, local_opts)

      activity_mount ->
        with {:ok, pid} <- ActivityMounts.lookup(state.activity_mount_supervisor, activity_mount),
             do: GenServer.call(pid, {__MODULE__, :diagnostics, mode, local_opts})
    end
  end

  @spec diagnostic_local(map(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  defp diagnostic_local(state, :operational, opts),
    do: Spectre.Server.Diagnostics.read(state, opts)

  defp diagnostic_local(state, {:trace, interaction}, opts),
    do: Spectre.Server.Diagnostics.read_trace(state, interaction, opts)

  defp diagnostic_local(_, _, _), do: {:error, :invalid_diagnostic_query}

  @spec diagnostic_correlate(map(), term(), keyword(), map()) :: {:ok, map()} | {:error, term()}
  defp diagnostic_correlate(state, {:trace, interaction}, opts, snapshot) do
    if Keyword.has_key?(state.opts, :activity_mount) do
      {:ok, snapshot}
    else
      gam_opts = opts |> Keyword.take([:limit, :cursor]) |> Keyword.put(:interaction, interaction)

      case diagnostic_managed_call(state, :diagnostics, [gam_opts, state.consumer]) do
        {:ok, gam} ->
          {:ok, Map.put(snapshot, :gam, gam)}

        {:error, :managed_gam_not_configured} ->
          coverage =
            Map.put(snapshot.coverage, :gam, %{
              available: false,
              reason: :managed_gam_not_configured
            })

          {:ok, snapshot |> Map.put(:gam, nil) |> Map.put(:coverage, coverage)}

        {:error, _} = error ->
          error
      end
    end
  end

  defp diagnostic_correlate(_, _, _, snapshot), do: {:ok, snapshot}

  @spec accept_decision(map(), String.t(), :confirm | :reject, String.t()) :: tuple()
  defp accept_decision(state, ref, decision, proof) do
    pending = Map.get(state.pending, state.foreground)

    if pending && get_in(pending, [:presentation, Access.key(:ref)]) == ref &&
         pending.status == :foreground do
      input = Spectre.Input.new(if decision == :confirm, do: "confermo", else: "annulla")
      accept_input(state, input, nil, nil, {pending.id, pending.revision}, proof)
    else
      {:reply, {:error, :stale_presentation}, state}
    end
  end

  @spec textual_consent_proof(map(), Spectre.Input.t(), pid()) :: String.t() | nil
  defp textual_consent_proof(%{gam: {Managed, _}} = state, input, caller) do
    with true <- caller == state.consumer,
         %{kind: :consent, presentation: %{ref: ref}} <- Map.get(state.pending, state.foreground),
         {:ok, proof} <- authorize_reply(state, ref, input.text, caller) do
      proof
    else
      _ -> nil
    end
  end

  defp textual_consent_proof(_state, _input, _caller), do: nil

  @spec authorize_reply(map(), binary(), binary(), pid()) :: {:ok, binary()} | {:error, term()}
  defp authorize_reply(state, ref, text, caller) do
    case decision_from_text(text) do
      nil -> managed_call(state, :authorize_input, [ref, text, caller])
      decision -> managed_call(state, :authorize_decision, [ref, decision, caller])
    end
  end

  @spec decision_from_text(String.t()) :: :confirm | :reject | nil
  defp decision_from_text(text) do
    case String.downcase(String.trim(text)) do
      answer when answer in ["yes", "confirm", "confermo", "si", "sì"] -> :confirm
      answer when answer in ["no", "cancel", "annulla"] -> :reject
      _ -> nil
    end
  end

  @spec dispatch_decision(map(), term(), binary(), atom(), GenServer.from()) :: tuple()
  defp dispatch_decision(state, activity_mount, ref, decision, {caller, _} = from)
       when activity_mount in [nil, :agent] do
    with true <- valid_decision_target?(Map.get(state.pending, state.foreground), ref),
         {:ok, proof} <- managed_call(state, :authorize_decision, [ref, decision, caller]) do
      accept_decision(state, ref, decision, proof)
    else
      false -> start_activity_decision(state, ref, decision, from)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp dispatch_decision(state, activity_mount, ref, decision, from) do
    case ActivityMounts.lookup(state.activity_mount_supervisor, activity_mount) do
      {:ok, child} ->
        start_decision_query(state, child, from, ref, decision)
        {:noreply, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp start_activity_decision(state, ref, decision, {caller, _} = from) do
    with {:ok, pid, token, revision} <- ActivityBinding.presentation(state, ref),
         {:ok, proof} <- managed_call(state, :authorize_decision, [ref, decision, caller]) do
      relay_activity_decision(
        state,
        pid,
        {Activities, token, :decision, revision, ref, decision, proof},
        from
      )
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :stale_presentation}, state}
    end
  end

  defp relay_activity_decision(state, ref, decision, proof, from, fallback) do
    case ActivityBinding.presentation(state, ref) do
      {:ok, pid, token, revision} ->
        relay_activity_decision(
          state,
          pid,
          {Activities, token, :decision, revision, ref, decision, proof},
          from
        )

      _ ->
        {:reply, fallback, state}
    end
  end

  defp relay_activity_decision(state, pid, message, from) do
    case Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
           GenServer.reply(from, activity_decision_reply(pid, message))
         end) do
      {:ok, _pid} -> {:noreply, state}
      {:error, _reason} -> {:reply, {:error, :activity_unavailable}, state}
    end
  end

  defp activity_decision_reply(pid, message) do
    GenServer.call(pid, message, 2_500)
  catch
    :exit, {:timeout, _} -> {:error, :decision_outcome_unknown}
    :exit, _ -> {:error, :activity_unavailable}
  end

  @spec start_decision_query(map(), pid(), GenServer.from(), binary(), atom()) :: {:ok, pid()}
  defp start_decision_query(state, child, from, ref, decision) do
    owner = self()
    token = state.control

    Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
      result = Failure.capture(fn -> foreground_activity_mount_pending(child) end)
      send(owner, {__MODULE__, token, :decision_ready, from, child, ref, decision, result})
    end)
  end

  @spec valid_decision_target?(map() | nil, binary()) :: boolean()
  defp valid_decision_target?(
         %{kind: :consent, status: :foreground, presentation: %{ref: ref}},
         ref
       ),
       do: true

  defp valid_decision_target?(_pending, _ref), do: false

  @spec start_transport_query(map(), pid(), GenServer.from(), term(), keyword()) :: {:ok, pid()}
  defp start_transport_query(state, child, from, value, opts) do
    owner = self()
    token = state.control

    Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
      result = Failure.capture(fn -> foreground_activity_mount_pending(child) end)
      send(owner, {__MODULE__, token, :transport_ready, from, child, value, opts, result})
    end)
  end

  @spec foreground_activity_mount_pending(pid()) :: map() | nil
  defp foreground_activity_mount_pending(child) do
    status = GenServer.call(child, {__MODULE__, :status}, 1_500)
    Enum.find(status.pending, &(Map.get(&1, :status) == :foreground))
  end

  @spec relay_request(map(), pid(), GenServer.from(), tuple()) :: {:ok, pid()}
  defp relay_request(state, child, from, request) do
    token = state.control

    Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
      reply =
        case call_activity_mount(child, token, request) do
          {:ok, reply} -> reply
          {:error, reason} -> {:error, {:activity_mount_unavailable, reason}}
        end

      GenServer.reply(from, reply)
    end)
  end

  defp call_activity_mount(child, token, request) do
    Failure.capture(fn -> activity_mount_reply(child, token, request) end)
  end

  defp activity_mount_reply(child, token, request) do
    GenServer.call(child, {__MODULE__, :relay, token, request}, 2_000)
  catch
    :exit, {:timeout, _} when elem(request, 0) == :decision ->
      {:error, :decision_outcome_unknown}
  end

  @spec accept_relay_input(map(), term(), keyword(), binary() | nil) :: tuple()
  defp accept_relay_input(state, value, opts, proof) do
    input = Spectre.Input.new(value)

    with :ok <- Spectre.Input.validate(input),
         :ok <- validate_input_options(opts),
         :ok <- validate_pending_target(state, Keyword.get(opts, :pending)) do
      accept_input(state, input, nil, nil, Keyword.get(opts, :pending), proof)
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @spec input_event(map(), Spectre.Input.t(), map() | nil, binary() | nil) :: map()
  defp input_event(state, input, dispatch, invocation) do
    id = invocation || Spectre.Identity.uuid7()

    event = %{
      id: id,
      input: input,
      routing: %{},
      steps: 0,
      phase: :preparing,
      sequence: state.sequence + 1,
      received_at: System.system_time(:millisecond)
    }

    event =
      if is_map(dispatch),
        do:
          event
          |> Map.put(:activity_mount_dispatch, dispatch.key)
          |> Map.put(:routing, dispatch.routing)
          |> Map.put(:memory, Map.get(dispatch, :memory))
          |> Map.put(:received_at, Map.get(dispatch, :received_at, event.received_at)),
        else: event

    if invocation, do: Map.put(event, :delegated, true), else: event
  end

  defp server_binding(agent) do
    cond do
      function_exported?(agent, :__spectre_server__, 0) ->
        agent.__spectre_server__()

      function_exported?(agent, :__spectre_config__, 0) ->
        Keyword.fetch!(agent.__spectre_config__(), :server)

      true ->
        raise ArgumentError, "Agent has no Server binding; configure server:"
    end
  end

  defp validate_input_options([]), do: :ok

  defp validate_input_options(pending: {id, revision})
       when not is_nil(id) and is_integer(revision) and revision > 0, do: :ok

  defp validate_input_options(_opts), do: {:error, :unsupported_input_options}

  @spec validate_pending_target(map(), nil | {term(), pos_integer()}) :: :ok | {:error, atom()}
  defp validate_pending_target(_state, nil), do: :ok

  defp validate_pending_target(state, {id, revision}) do
    case InputWait.find(state.pending, {id, revision}) do
      %{input_wait: wait} -> if InputWait.live?(wait), do: :ok, else: {:error, :stale_pending}
      nil -> validate_legacy_pending(state, id, revision)
    end
  end

  defp validate_legacy_pending(%{foreground: id, pending: pending}, id, revision) do
    if match?(%{revision: ^revision, status: :foreground}, pending[id]),
      do: :ok,
      else: {:error, :stale_pending}
  end

  defp validate_legacy_pending(_state, _id, _revision), do: {:error, :stale_pending}

  # A checkpoint made before direct delivery can still contain an addressed answer.
  defp begin_input(state, %{target_activity: _} = event), do: prepared_input(state, event)

  defp begin_input(state, event) do
    history =
      Enum.take(
        state.history ++ [%{id: event.id, user: event.input.text, assistant: ""}],
        -Keyword.get(state.opts, :history_limit, 50)
      )

    state = %{state | current: event, history: history}

    if Map.has_key?(event, :activity_mount_dispatch),
      do: prepared_input(state, event),
      else: start_input_preparation(state, event)
  end

  defp prepared_input(state, %{activity_mount_dispatch: key} = event) do
    apply_worker_result(state, %{kind: :route, event: event}, {:ok, key, event.routing})
  end

  defp prepared_input(state, %{delegated: true} = event), do: route(state, event)

  defp prepared_input(state, %{target_activity: _} = event),
    do: dispatch_focused_input(state, event) |> finish()

  defp prepared_input(state, %{target_pending: {_id, _revision} = target} = event) do
    if InputWait.find(state.pending, target),
      do: prepare_interrupt(state, event),
      else: after_interrupt(state, event)
  end

  defp prepared_input(state, event), do: prepare_interrupt(state, event)

  defp prepare_interrupt(state, event) do
    worker(state, :interrupt, nil, event, [], fn ->
      Spectre.Server.PreRoute.interrupt(state.agent, event.input, service_context(state, event))
    end)
  end

  defp after_interrupt(state, event) do
    case validate_pending_target(state, Map.get(event, :target_pending)) do
      :ok ->
        dispatch_pending_input(state, event)

      {:error, :stale_pending} ->
        conversation(state, :handle_result, [:pending, {:consent, :stale_input}], event)
        |> finish()
    end
  end

  @spec dispatch_pending_input(map(), map()) :: map()
  defp dispatch_pending_input(state, event) do
    result =
      case InputWait.find(state.pending, Map.get(event, :target_pending)) do
        %{id: id} -> resolve_input_wait(state, id, event.input, event)
        nil -> dispatch_focused_input(state, event)
      end

    finish(result)
  end

  defp dispatch_focused_input(state, %{target_activity: target} = event) do
    case relay_activity_input(state, target, event.input) do
      :ok -> :ok
      error -> notify(state, {:activity_input_error, event.id, error})
    end

    state
  end

  defp dispatch_focused_input(state, event) do
    case Map.get(state.pending, state.foreground) do
      nil ->
        case relay_activity_input(state, nil, event.input) do
          :ok ->
            state

          :unmatched ->
            route(state, event)

          error ->
            notify(state, {:activity_input_error, event.id, error})
            state
        end

      %{id: id, input_wait: %{accept: accept} = wait} ->
        if InputWait.live?(wait) and InputWait.matches?(accept, event.input.text),
          do: resolve_input_wait(state, id, event.input, event),
          else: state |> suspend_pending(id) |> route(event)

      pending ->
        event =
          Map.put(event, :pending_snapshot, %{
            id: pending.id,
            revision: Map.get(pending, :revision, 1)
          })

        conversation(state, :handle_pending, [pending, event.input], event)
    end
  end

  defp relay_activity_input(%{activity: %{}}, nil, _input), do: :unmatched

  defp relay_activity_input(state, target, input) do
    case ActivityBinding.owner(state, :existing) do
      {:ok, {owner, _}} -> Activities.input(owner, target, input)
      _ -> :unmatched
    end
  end

  defp resolve_input_wait(state, id, input, event) do
    command = %Command{kind: :resolve_await, args: [id, {:ok, %{input | raw: nil}}]}
    execute(state, command, event)
  end

  defp configure_input_wait(state, %{status: :foreground} = pending, opts, event) do
    if targeted_input_wait?(state, opts, event) do
      status = if is_nil(opts[:accept]), do: :background, else: :foreground
      InputWait.put(%{pending | status: status}, state.active_command, opts)
    else
      pending
    end
  end

  defp configure_input_wait(_state, pending, _opts, _event), do: pending

  defp foreground_wait?(state, opts, event),
    do:
      Keyword.get(opts, :foreground, false) and
        (not targeted_input_wait?(state, opts, event) or not is_nil(opts[:accept]))

  defp targeted_input_wait?(state, opts, event),
    do:
      not is_nil(state.activity) or not is_nil(FlowPort.owner(flow_route(event))) or
        not is_nil(opts[:accept]) or not is_nil(opts[:prompt])

  defp publish_input_wait(state, %{input_wait: wait}) do
    state = Checkpoint.save(state)

    case state.activity do
      %{revision: revision} -> ActivityBinding.report(state, {:waiting_input, revision, wait})
      nil -> notify(state, {:waiting_input, InputWait.public(wait)})
    end

    state
  end

  defp publish_input_wait(state, _pending), do: state

  defp inherit_flow_route(event, %{routing: routing} = origin) do
    if FlowPort.owner(flow_route(origin)), do: %{event | routing: routing}, else: event
  end

  defp inherit_flow_route(event, _origin), do: event

  defp route(state, %{pre_route_done: true} = event) do
    worker(state, :route, nil, event, [], fn ->
      opts = [
        assigns: state.assigns,
        runtime_scope: Keyword.get(state.opts, :runtime_scope),
        current_flow: state.current_flow,
        current_scope: state.current_scope,
        state_data: %{chat_history: Enum.reject(state.history, &(&1.id == event.id))},
        stack_runtime: Keyword.get(state.opts, :stack_runtime)
      ]

      case Map.get(state.services, :router) do
        nil -> Spectre.Server.Router.route(state.agent, event.input, opts)
        binding -> invoke(binding, :route, [state.agent, event.input, opts])
      end
    end)
  end

  defp route(state, event) do
    worker(state, :pre_route, nil, event, [], fn ->
      context = service_context(state, event)

      case Spectre.Activity.Chat.interpret(state, event, context) do
        :cont -> Spectre.Server.PreRoute.handle(state.agent, event.input, context)
        action -> {:activity_chat, action}
      end
    end)
  end

  defp worker_result(state, %{pending_id: id} = worker, result) when not is_nil(id) do
    if Map.has_key?(state.pending, id),
      do: apply_worker_result(state, worker, result),
      else: state
  end

  defp worker_result(state, worker, result), do: apply_worker_result(state, worker, result)

  defp apply_worker_result(state, %{kind: :interrupt, event: event}, :cont),
    do: after_interrupt(state, event)

  defp apply_worker_result(state, %{kind: :interrupt, event: event}, {:interrupt, key, metadata}) do
    if not is_nil(state.foreground) and PendingLifecycle.configured?(state) do
      event = %{event | routing: Map.put(metadata, :route_key, key)}

      commands = [
        %Command{
          kind: :route_current_input,
          args: [],
          opts: [suspend: state.foreground, lifecycle_interrupt: true]
        },
        %Command{kind: :dispatch_interrupt, args: [], opts: []}
      ]

      enqueue_runtime_commands(state, commands, event)
    else
      state = if state.foreground, do: suspend_pending(state, state.foreground), else: state
      apply_worker_result(state, %{kind: :route, event: event}, {:ok, key, metadata})
    end
  end

  defp apply_worker_result(state, %{kind: :pre_route, event: event}, {:activity_chat, decision}),
    do: conversation(state, :activity_chat, [decision], event)

  defp apply_worker_result(state, %{kind: :pre_route, event: event}, :cont) do
    event = Map.put(event, :pre_route_done, true)
    route(update_current(state, event), event)
  end

  defp apply_worker_result(state, %{kind: :pre_route, event: event}, {:handled, text}) do
    conversation(
      state,
      :handle_result,
      [:pre_route, {:generated, %{text: text, proposals: []}}],
      event
    )
  end

  defp apply_worker_result(state, %{kind: :interrupt, event: event}, {:error, reason}) do
    notify(state, {:routing_evidence_error, event_id(event), :interrupt, reason})
    after_interrupt(state, event)
  end

  defp apply_worker_result(state, %{kind: :pre_route, event: event}, {:error, reason}),
    do: conversation(state, :handle_result, [:pre_route, {:error, reason}], event)

  defp apply_worker_result(state, %{kind: :prepare_input, event: event}, {:ok, input, memory}) do
    event =
      event |> Map.put(:input, input) |> Map.put(:memory, memory) |> Map.put(:phase, :routing)

    state = update_current(state, event)
    prepared_input(state, event)
  end

  defp apply_worker_result(state, %{kind: :prepare_input, event: event}, {:error, reason}) do
    conversation(state, :handle_result, [:input, {:error, reason}], event)
  end

  defp apply_worker_result(state, %{kind: :release_command}, result) do
    if not match?({:ok, _}, result) and result != :ok,
      do: notify(state, {:journal_cleanup_error, result})

    state
  end

  defp apply_worker_result(state, %{kind: kind, tag: nil, event: event}, result)
       when kind in [:start_activity, :signal_activity, :cancel_activity] do
    if match?({:error, _}, result),
      do: notify(state, {:activity_command_failed, event_id(event), kind, result})

    state
  end

  defp apply_worker_result(state, %{kind: :remember, event: event}, result) do
    if result != :ok, do: notify(state, {:memory_error, event_id(event), result})
    state
  end

  defp apply_worker_result(state, %{kind: :route, event: event}, result) do
    case result do
      {:ok, key, routing} when is_map(routing) ->
        event = %{
          event
          | routing: Map.put(routing, :route_key, key),
            input: Map.get(routing, :input, event.input)
        }

        state = update_current(state, event)
        selected = Map.get(routing, :route)

        state =
          if selected,
            do: %{state | current_flow: selected.flow, current_scope: selected.scope},
            else: state

        dispatch_flow(state, key, event)

      {:unmatched, routing} when is_map(routing) ->
        event = %{event | routing: routing}
        state = update_current(state, event)
        conversation(state, :handle_flow, [:unmatched, event.input], event)

      {:error, reason} ->
        event = %{event | routing: %{reason: {:classifier_error, reason}}}
        state = update_current(state, event)
        conversation(state, :handle_flow, [:unmatched, event.input], event)

      other ->
        worker_result(
          state,
          %{kind: :route, event: event},
          {:error, {:invalid_router_result, other}}
        )
    end
  end

  defp apply_worker_result(state, %{kind: :delegate_route, event: event}, {:delegated, details}) do
    notify(state, {:delegated, event_id(event), details})
    state
  end

  defp apply_worker_result(state, %{kind: :respond, event: event} = worker, {:rendered, text})
       when is_binary(text) do
    command = %Command{kind: :respond, args: [text], opts: Map.get(worker, :opts, [])}
    state = execute(%{state | active_command: Map.get(worker, :command_id)}, command, event)
    %{state | active_command: nil}
  end

  defp apply_worker_result(
         state,
         %{kind: kind, tag: tag, event: event} = worker,
         {:pending, data}
       )
       when kind in [:propose, :confirm_pending, :explain_pending, :resume_pending] and
              is_map(data) do
    id = Map.get(worker, :pending_id) || make_pending_id()
    previous = Map.get(state.pending, id, %{})

    pending =
      Map.merge(Map.delete(data, :close_schedule), %{
        id: id,
        kind: :consent,
        status: shown_pending_status(state, worker, id, data),
        revision: Map.get(previous, :revision, 0) + 1,
        shown_at_sequence: state.sequence,
        on_result: Map.get(previous, :on_result, tag),
        explicit_on_result:
          Map.get(previous, :explicit_on_result, Map.get(worker, :explicit_on_result, false)),
        command_id: Map.get(previous, :command_id, Map.get(worker, :command_id)),
        origin: Map.get(previous, :origin, event)
      })

    foreground =
      if pending.status == :foreground,
        do: id,
        else: if(state.foreground == id, do: nil, else: state.foreground)

    state = %{state | pending: Map.put(state.pending, id, pending), foreground: foreground}

    notify_consent_pending(state, pending, event)

    state
    |> arm_pending_timer(pending)
    |> reconcile_close_timers()
    |> apply_deferred_approval(pending)
  end

  defp apply_worker_result(
         state,
         %{kind: :lifecycle_completion} = completion,
         {:pending_lifecycle, result}
       ),
       do: lifecycle_callback(state, completion, result)

  defp apply_worker_result(state, %{tag: tag, event: event} = worker, result) do
    state =
      case Map.get(worker, :pending_id) do
        nil ->
          state

        id ->
          # A bridge error leaves the unresolved consent available for retry
          # or explanation. A terminal result resolves it.
          pending = Map.get(state.pending, id)

          if (match?({:error, _}, result) and pending) && pending.kind == :consent do
            restore_failed_pending(state, worker, pending)
          else
            delete_pending(state, id)
          end
      end

    conversation(state, :handle_result, [tag, result], event)
  end

  defp apply_deferred_approval(state, %{status: :foreground, presentation: %{ref: ref}}) do
    case managed_call(state, :pending_approval, [ref]) do
      {:decision, _, ^ref, decision, proof} ->
        {:reply, _, state} = accept_decision(state, ref, decision, proof)
        state

      _ ->
        state
    end
  end

  defp apply_deferred_approval(state, _pending), do: state

  defp notify_consent_pending(state, pending, event) do
    cond do
      is_nil(state.activity) or state.opts[:activity_mount] != nil ->
        notify(state, {:pending, event_id(event), pending.id})

      pending.status == :foreground ->
        ActivityBinding.report(
          state,
          {:pending, pending.presentation.ref, activity_show_ref(pending)}
        )

      true ->
        :ok
    end
  end

  @spec dispatch_flow(map(), term(), map()) :: map()
  defp dispatch_flow(state, {{{:activity_mount, id}, _flow}, _label} = key, event)
       when not is_nil(state.activity_mount_supervisor) do
    if Enum.any?(ActivityMounts.mounts(state.agent), &(&1.id == id)) do
      command = %Command{kind: :delegate_route, args: [id], opts: [on_result: :delegate]}
      event = %{event | phase: :commands}
      state = state |> acquire_result() |> update_current(event)
      enqueue_runtime_commands(state, [command], event)
    else
      conversation(state, :handle_flow, [key, event.input], event)
    end
  end

  defp dispatch_flow(state, key, event) do
    scope = Keyword.get(state.opts, :runtime_scope)

    if is_nil(scope) or event.routing[:scope] == scope do
      conversation(
        state,
        :handle_flow,
        [ActivityMounts.local_key(key, state.opts), event.input],
        event
      )
    else
      conversation(
        state,
        :handle_result,
        [:delegate, {:error, :activity_mount_route_scope_mismatch}],
        event
      )
    end
  end

  defp shown_pending_status(state, worker, id, data) do
    cond do
      Map.get(worker, :uncertain, false) or state.foreground not in [nil, id] -> :suspended
      not Map.get(worker, :recovered, false) -> :foreground
      live_presentation?(state, data) -> :foreground
      true -> :suspended
    end
  end

  defp live_presentation?(%{gam_reattached: true, managed_owner: owner}, %{
         presentation: %{ref: ref}
       }),
       do: Managed.presentation_ready?(owner, ref)

  defp live_presentation?(_state, _data), do: false

  defp restore_failed_pending(state, worker, pending) do
    previous = Map.get(pending, :previous_status, :suspended)

    status =
      if Map.get(worker, :recovered, false) or pending.status == :uncertain or
           (previous == :foreground and state.foreground != pending.id),
         do: :suspended,
         else: previous

    restored = pending |> Map.put(:status, status) |> Map.delete(:previous_status)
    state = %{state | pending: Map.put(state.pending, pending.id, restored)}

    state
    |> arm_pending_timer(restored)
    |> reconcile_close_timers()
    |> close_deferred_pending(worker, restored)
  end

  defp close_deferred_pending(
         state,
         worker,
         %{close_schedule: %{fired: true} = schedule} = pending
       ) do
    if pending.status not in [:resolving, :uncertain] and
         not Map.get(worker, :recovered, false) and not Map.get(worker, :uncertain, false) and
         schedule.deadline <= System.system_time(:millisecond) do
      timer = %{
        id: pending.id,
        schedule_id: schedule.command_id,
        revision: schedule.revision,
        deadline: schedule.deadline,
        reason: schedule.reason,
        policy_ref: schedule.policy_ref
      }

      id = schedule.command_id <> ":after:" <> Map.fetch!(worker, :command_id)
      timed_close(state, timer, id)
    else
      state
    end
  end

  defp close_deferred_pending(state, _worker, _pending), do: state

  defp update_current(%{current: %{id: id}} = state, %{id: id} = event),
    do: %{state | current: event}

  defp update_current(state, _event), do: state

  defp conversation(%{activity: %{finishing: true}} = state, _callback, _args, _event), do: state

  defp conversation(
         %{activity: %{steps: steps}, max_steps: limit} = state,
         _callback,
         _args,
         _event
       )
       when steps >= limit,
       do: finish_activity(state, {:failed, :step_limit})

  defp conversation(state, callback, args, event) do
    state =
      if state.activity && !state.opts[:activity_mount],
        do: update_in(state.activity.steps, &(&1 + 1)),
        else: state

    event = if event, do: %{event | steps: event.steps + 1}, else: nil
    state = update_current(state, event)
    {ctx, dispatch} = context(state, event)

    case Failure.capture(fn ->
           prepare_conversation(state, callback, args, event, ctx, dispatch)
           |> prepare_conversation_acquisition(state, dispatch)
         end) do
      {:ok, {:stale_consent, on_result}} ->
        conversation(state, :handle_result, [on_result, {:consent, :stale_input}], event)

      {:ok, prepared} ->
        commit_acquisition(prepared)

      {:error, reason} ->
        quarantine_callback(state, callback, event, reason)
    end
  end

  defp prepare_conversation_acquisition({:stale_consent, _} = stale, _state, _dispatch), do: stale

  defp prepare_conversation_acquisition(returned, state, dispatch),
    do: prepare_acquisition(state, returned, dispatch)

  defp prepare_conversation(state, callback, args, event, ctx, dispatch) do
    if event && event.steps > state.max_steps,
      do: raise(ArgumentError, "Server interaction step limit exceeded")

    if callback == :handle_result do
      [tag, result] = args

      Spectre.Server.Contracts.validate_result!(callback_owner(state, event), tag, result, %{
        interaction_id: event_id(event),
        command_id: get_in(state.inbox, [state.processing_result, :worker, :command_id])
      })
    end

    returned = call_conversation(state, callback, args, event, ctx)
    validate_context!(returned, dispatch)

    case expired_schedule(state, returned.commands) do
      nil -> prepare_current_conversation(state, returned, event)
      _pending -> returned
    end
  end

  defp call_conversation(_state, :activity_chat, [decision], _event, ctx),
    do: Spectre.Activity.Chat.acquire(decision, ctx)

  defp call_conversation(state, :handle_flow, args, event, ctx) do
    route = flow_route(event)

    case FlowPort.owner(route) do
      {_, _, module} -> module.handle_flow(route.label, ctx.input, ctx)
      nil -> apply(state.server, :handle_flow, args ++ [ctx])
    end
  end

  defp call_conversation(state, :handle_result, [tag, result], event, ctx) do
    module = callback_owner(state, event)

    if function_exported?(module, :handle_result, 3),
      do: module.handle_result(tag, result, ctx),
      else: Spectre.Server.default_result(tag, result, ctx)
  end

  defp call_conversation(state, callback, args, _event, ctx),
    do: apply(state.server, callback, args ++ [ctx])

  defp callback_owner(state, event) do
    case FlowPort.owner(flow_route(event)) do
      {_, _, module} -> module
      nil -> state.server
    end
  end

  defp flow_route(%{routing: %{route: %Spectre.Route{} = route}}), do: route
  defp flow_route(_event), do: nil

  defp prepare_current_conversation(state, returned, event) do
    case stale_confirmation(state, returned.commands, event) do
      nil -> validate_conversation_commands(state, returned, event)
      pending -> {:stale_consent, pending.on_result}
    end
  end

  defp expired_schedule(state, commands) do
    Enum.find_value(commands, fn
      %Command{kind: kind, args: [id]}
      when kind in [:confirm_pending, :reject_pending, :resume_pending, :explain_pending] ->
        expired_pending(state, Map.get(state.pending, id))

      _ ->
        nil
    end)
  end

  defp expired_pending(state, %{close_schedule: %{deadline: deadline}} = pending) do
    if deadline <= System.system_time(:millisecond) and PendingLifecycle.configured?(state),
      do: pending
  end

  defp expired_pending(_state, _pending), do: nil

  defp validate_conversation_commands(state, returned, event) do
    validate_stateful_commands!(state, returned.commands, event)

    if event && returned.commands == [],
      do: raise(ArgumentError, "foreground callback must choose a next step")

    returned
  end

  defp stale_confirmation(_state, _commands, nil), do: nil

  defp stale_confirmation(state, commands, event) do
    Enum.find_value(commands, fn
      %Command{kind: kind, args: [id]} when kind in [:confirm_pending, :reject_pending] ->
        stale_pending(state, Map.get(state.pending, id), event)

      _ ->
        nil
    end)
  end

  defp stale_pending(state, %{kind: :consent} = pending, event) do
    if pending.status != :foreground or state.foreground != pending.id or
         not confirmation_event?(pending, event),
       do: pending
  end

  defp stale_pending(_state, _pending, _event), do: nil

  defp quarantine_callback(state, callback, event, reason) do
    state =
      if state.activity,
        do: finish_activity(state, {:failed, :activity_callback_failed}),
        else: state

    state = discard_quarantined_following(state)
    {state, failure} = Failure.quarantine(state, callback, event, reason)
    state = if event, do: update_current(state, Map.put(event, :phase, :commands)), else: state
    state = Checkpoint.save(state)
    notify(state, {:callback_error, event_id(event), callback, reason})
    state |> callback_error_handler(failure, event) |> drain_released_commands()
  end

  defp discard_quarantined_following(state) do
    case Map.get(state.inbox, state.processing_result) do
      %{worker: %{kind: :lifecycle_completion}, result: {:pending_lifecycle, result}} = entry ->
        release_lifecycle_following(state, %{
          entry
          | result: {:pending_lifecycle, Map.put(result, :status, :ignored)}
        })

      _ ->
        state
    end
  end

  defp drain_released_commands(state) do
    entries = state.released_commands
    execute_entries(%{state | released_commands: []}, entries)
  end

  defp callback_error_handler(state, failure, event) do
    attempts =
      Enum.count(state.dead_letters, fn {_id, entry} ->
        if is_nil(failure.interaction),
          do: entry.id == failure.id,
          else: entry.interaction == failure.interaction
      end)

    if attempts <= Keyword.get(state.opts, :max_callback_error_attempts, 1) do
      dispatch_error_handler(state, failure, event, Keyword.get(state.opts, :on_callback_error))
    else
      state
    end
  end

  defp dispatch_error_handler(state, failure, event, {module, function})
       when is_atom(module) and is_atom(function),
       do: invoke_error_handler(state, failure, event, module, function)

  defp dispatch_error_handler(state, _failure, _event, nil), do: state

  defp dispatch_error_handler(state, failure, _event, _invalid) do
    notify(state, {:callback_error_handler_failed, failure.id, :invalid_handler})
    state
  end

  defp invoke_error_handler(state, failure, event, module, function) do
    {ctx, dispatch} = context(state, event)

    result =
      Failure.capture(fn ->
        returned = apply(module, function, [failure, ctx])
        validate_context!(returned, dispatch)
        validate_stateful_commands!(state, returned.commands, event)
        prepare_acquisition(state, returned, dispatch)
      end)

    case result do
      {:ok, prepared} ->
        commit_acquisition(prepared)

      {:error, reason} ->
        notify(state, {:callback_error_handler_failed, failure.id, reason})
        state
    end
  end

  defp delegate_otp(callback, args, state) do
    {ctx, dispatch} = context(state, nil)
    result = apply(state.server, callback, args ++ [ctx])

    case result do
      {:reply, reply, returned} ->
        {:reply, reply, acquire(state, returned, dispatch) |> finish()}

      {:reply, reply, returned, action} ->
        {:reply, reply, acquire(state, returned, dispatch) |> finish(), otp_action(action)}

      {:noreply, returned} ->
        {:noreply, acquire(state, returned, dispatch) |> finish()}

      {:noreply, returned, action} ->
        {:noreply, acquire(state, returned, dispatch) |> finish(), otp_action(action)}

      {:stop, reason, returned} ->
        {:stop, reason, acquire(state, returned, dispatch)}

      {:stop, reason, reply, returned} ->
        {:stop, reason, reply, acquire(state, returned, dispatch)}

      other ->
        raise ArgumentError, "invalid #{callback} return: #{inspect(other)}"
    end
  end

  defp otp_action({:continue, value}), do: {:continue, {__MODULE__, value}}
  defp otp_action(:hibernate), do: :hibernate
  defp otp_action(:infinity), do: :infinity
  defp otp_action(n) when is_integer(n) and n >= 0, do: n
  defp otp_action(other), do: raise(ArgumentError, "invalid OTP action: #{inspect(other)}")

  defp context(state, event) do
    token = make_ref()

    ctx = %Context{
      agent: state.agent,
      session: state.submission_epoch,
      assigns: state.assigns,
      private: state.private,
      identity: state.identity,
      activity_mount: Keyword.get(state.opts, :activity_mount),
      activity: ActivityBinding.public(state),
      interaction: if(event, do: event.id),
      input: if(event, do: event.input),
      routing: ActivityMounts.routing(state, event),
      memory: if(event, do: Map.get(event, :memory)),
      pending: Map.get(state.pending, state.foreground),
      pending_by_id: state.pending,
      dispatch_token: token
    }

    {ctx, %{token: token, event: event}}
  end

  defp validate_context!(
         %Context{dispatch_token: token, assigns: assigns, private: private, commands: commands},
         %{
           token: token
         }
       )
       when is_map(assigns) and is_map(private) and is_list(commands) do
    Enum.each(commands, fn command ->
      case Command.validate(command) do
        :ok -> :ok
        {:error, reason} -> raise ArgumentError, "invalid Server command: #{inspect(reason)}"
      end
    end)
  end

  defp validate_context!(_, _), do: raise(ArgumentError, "invalid or stale Server context")

  defp acquire(state, returned, dispatch),
    do: state |> prepare_acquisition(returned, dispatch) |> commit_acquisition()

  defp prepare_acquisition(state, returned, dispatch) do
    validate_context!(returned, dispatch)
    Spectre.Server.Contracts.validate_assigns!(state.server, returned.assigns)

    Spectre.Server.Contracts.validate_commands!(
      callback_owner(state, dispatch.event),
      returned.commands
    )

    case expired_schedule(state, returned.commands) do
      nil ->
        prepare_acquisition_commands(state, returned, dispatch, %{})

      pending ->
        command = %Command{
          kind: :close_pending,
          args: [pending.id],
          opts: [
            reason: pending.close_schedule.reason,
            if_revision: Map.get(pending, :revision, 1),
            if_schedule: pending.close_schedule.command_id
          ]
        }

        prepare_acquisition_commands(state, %{returned | commands: [command]}, dispatch, %{
          expiry_result: pending.on_result,
          policy_closed: true
        })
    end
  end

  defp prepare_acquisition_commands(state, returned, dispatch, extra) do
    tool_event =
      if Keyword.has_key?(state.opts, :activity_mount),
        do: %{routing: ActivityMounts.routing(state, dispatch.event)},
        else: dispatch.event

    normalized =
      Enum.map(returned.commands, fn command ->
        command
        |> scope_input_wait(dispatch.event)
        |> then(&Tool.normalize(state, &1, tool_event))
        |> then(&ActivityBinding.authorize(state, &1))
        |> then(fn {normalized, origin} ->
          {ActivityBinding.resolve(state, normalized), origin}
        end)
        |> ActivityMounts.authorize(state)
        |> action_policy(state, returned)
      end)

    commands = Enum.map(normalized, &elem(&1, 0))

    Enum.each(commands, fn command ->
      case Command.validate_internal(command) do
        :ok ->
          :ok

        {:error, reason} ->
          raise ArgumentError, "invalid normalized Server command: #{inspect(reason)}"
      end
    end)

    validate_stateful_commands!(state, commands, dispatch.event)

    if dispatch.event && returned.commands == [],
      do: raise(ArgumentError, "foreground callback must choose a next step")

    state = %{state | assigns: returned.assigns, private: returned.private}

    state =
      if dispatch.event,
        do: update_current(state, Map.put(dispatch.event, :phase, :commands)),
        else: state

    state = acquire_result(state)
    released = state.released_commands
    state = %{state | released_commands: []}

    entries =
      Enum.zip(normalized, returned.commands)
      |> Enum.map(fn {{command, origin}, original} ->
        entry =
          Map.merge(
            %{
              command: command,
              event: continuation_event(state, command, dispatch.event),
              execution_started: false,
              explicit_on_result: Keyword.has_key?(original.opts, :on_result)
            },
            extra
          )

        entry = if origin, do: Map.put(entry, :tool_origin, origin), else: entry
        {Spectre.Identity.uuid7(), entry}
      end)

    state = %{state | outbox: Map.merge(state.outbox, Map.new(entries))}
    validate_tool_state!(state)
    {:prepared, state, entries ++ released}
  end

  defp scope_input_wait(%Command{kind: :await_reply, args: [id], opts: opts} = cmd, event) do
    case FlowPort.owner(flow_route(event)) do
      {installation, scope, _} ->
        if Keyword.get(opts, :foreground, false) do
          %{
            cmd
            | args: [{:flow, installation, scope, id}],
              opts: Keyword.put_new(opts, :on_result, id)
          }
        else
          cmd
        end

      nil ->
        cmd
    end
  end

  defp scope_input_wait(cmd, _event), do: cmd

  defp continuation_event(state, %Command{kind: kind, args: [id]}, event)
       when kind in [:confirm_pending, :reject_pending, :explain_pending, :resume_pending] and
              not is_nil(event),
       do: inherit_flow_route(event, get_in(state.pending, [id, :origin]))

  defp continuation_event(_state, _command, event), do: event

  defp commit_acquisition({:prepared, state, entries}),
    do: execute_entries(Checkpoint.save(state), entries)

  @spec action_policy({Command.t(), term()}, map(), Context.t()) :: {Command.t(), term()}
  defp action_policy(
         {%Command{kind: :propose, args: [operation, args]} = command, origin},
         state,
         ctx
       ) do
    action = %{
      operation: operation,
      args: args,
      metadata: Keyword.get(command.opts, :proposal_metadata, %{})
    }

    result =
      if function_exported?(state.server, :handle_action, 2),
        do: state.server.handle_action(action, ctx),
        else: :default

    case result do
      :default ->
        {command, origin}

      :confirm ->
        {put_action_policy(command, %{confirm: true}), origin}

      {:confirm, policy} when is_map(policy) ->
        {put_action_policy(command, Map.put(policy, :confirm, true)), origin}

      {:reject, reason} ->
        case state.gam do
          {Managed, _} ->
            {put_action_policy(command, %{reject: reason}), origin}

          _ ->
            {%Command{
               kind: :tool_rejected,
               args: [{:error, {:action_rejected, reason}}],
               opts: command.opts
             }, origin}
        end

      other ->
        raise ArgumentError, "invalid handle_action return: #{inspect(other)}"
    end
  end

  defp action_policy(command, _state, _ctx), do: command

  @spec put_action_policy(Command.t(), map()) :: Command.t()
  defp put_action_policy(command, policy) do
    if Checkpoint.validate_value(policy) != :ok,
      do: raise(ArgumentError, "handle_action policy must be portable")

    %{command | opts: Keyword.put(command.opts, :action_policy, policy)}
  end

  defp validate_tool_state!(state) do
    if map_size(state.tool_bindings) > 0 do
      case Checkpoint.validate_state(state) do
        :ok -> :ok
        {:error, reason} -> raise ArgumentError, "Server state not portable: #{inspect(reason)}"
      end
    end
  end

  defp validate_stateful_commands!(state, commands, event) do
    if Enum.any?(commands, &(&1.kind in [:complete_activity, :fail_activity])) and
         (is_nil(state.activity) or length(commands) != 1),
       do: raise(ArgumentError, "an Activity terminal command must end its own callback")

    validate_unique_waits!(state, commands)
    validate_foreground_waits!(state, commands, event)
    Enum.each(commands, &validate_stateful_command!(state, &1, event))
  end

  defp validate_foreground_waits!(state, commands, event) do
    foreground =
      Enum.count(commands, fn command ->
        command.kind == :await_reply and foreground_wait?(state, command.opts, event)
      end)

    if foreground > 1 or (foreground > 0 and not is_nil(state.foreground)),
      do: raise(ArgumentError, "foreground wait cannot replace an active pending")
  end

  defp validate_unique_waits!(state, commands) do
    ids = for %Command{kind: :await_reply, args: [id]} <- commands, do: id
    duplicate? = length(ids) != MapSet.size(MapSet.new(ids))
    existing? = Enum.any?(ids, &Map.has_key?(state.pending, &1))
    if duplicate? or existing?, do: raise(ArgumentError, "duplicate pending id")
  end

  defp validate_stateful_command!(state, %Command{kind: kind, args: [id]}, event)
       when kind in [:confirm_pending, :reject_pending, :explain_pending, :resume_pending] do
    pending =
      case Map.fetch(state.pending, id) do
        {:ok, pending} -> pending
        :error -> raise ArgumentError, "unknown pending id"
      end

    assert_pending_available!(state, pending, kind, id)
    validate_pending_input!(state, pending, kind, id, event)
    validate_consent_input!(pending, kind, event)
  end

  defp validate_stateful_command!(_state, %Command{kind: :route_current_input}, nil),
    do: raise(ArgumentError, "re-routing requires an input interaction")

  defp validate_stateful_command!(state, %Command{kind: :route_current_input, opts: opts}, _event) do
    if Keyword.has_key?(opts, :suspend) and not Map.has_key?(state.pending, opts[:suspend]),
      do: raise(ArgumentError, "unknown pending id to suspend")
  end

  defp validate_stateful_command!(_state, _command, _event), do: :ok

  defp assert_pending_available!(_state, %{status: status}, _kind, _id)
       when status in [:resolving, :uncertain],
       do: raise(ArgumentError, "pending is already resolving or under reconciliation")

  defp assert_pending_available!(state, %{kind: :reply}, :resume_pending, id) do
    if state.foreground not in [nil, id],
      do: raise(ArgumentError, "foreground wait cannot replace an active pending")
  end

  defp assert_pending_available!(_state, _pending, _kind, _id), do: :ok

  defp validate_pending_input!(_state, _pending, :resume_pending, _id, _event), do: :ok

  defp validate_pending_input!(state, pending, _kind, id, event) do
    unless not is_nil(event) and pending.status == :foreground and state.foreground == id,
      do: raise(ArgumentError, "pending resolution requires its foreground input")
  end

  defp validate_consent_input!(%{kind: :consent} = pending, kind, event)
       when kind in [:confirm_pending, :reject_pending],
       do: validate_confirmation_event!(pending, event)

  defp validate_consent_input!(_pending, _kind, _event), do: :ok

  defp validate_confirmation_event!(pending, event) do
    unless confirmation_event?(pending, event),
      do: raise(ArgumentError, "confirmation input does not belong to this presentation revision")
  end

  defp confirmation_event?(pending, event) do
    expected = %{id: pending.id, revision: Map.get(pending, :revision, 1)}
    snapshot_valid? = Map.get(event, :pending_snapshot) == expected
    newer? = Map.get(event, :sequence, 0) > Map.get(pending, :shown_at_sequence, 0)
    different? = event.id != event_id(pending.origin)

    snapshot_valid? and newer? and different? and not Map.get(event, :delegated, false)
  end

  defp execute(state, %Command{kind: :no_response}, _event), do: state

  defp execute(state, %Command{kind: :respond, args: [content], opts: opts}, event)
       when is_atom(content) do
    worker(state, :respond, Keyword.get(opts, :on_result, :respond), event, opts, fn ->
      Spectre.Server.Services.respond(content, service_context(state, event), opts)
    end)
  end

  defp execute(state, %Command{kind: :respond, args: [content], opts: opts}, event) do
    notify(
      state,
      {:response, event_id(event), content,
       if(Keyword.get(state.opts, :checkpoint),
         do: Keyword.put_new(opts, :message_id, state.active_command),
         else: opts
       )}
    )

    history =
      Enum.map(state.history, fn turn ->
        if turn.id == event_id(event),
          do: Map.update!(turn, :assistant, &(&1 <> to_string(content))),
          else: turn
      end)

    state = %{state | history: history}

    if event do
      text =
        case Enum.find(history, &(&1.id == event.id)) do
          nil -> content
          turn -> turn.assistant
        end

      %{state | memory_dirty: Map.put(state.memory_dirty, event.id, %{event: event, text: text})}
    else
      state
    end
  end

  defp execute(state, %Command{kind: kind, args: args, opts: opts}, event)
       when kind in [:generate, :classify, :propose, :call_actor, :delegate, :delegate_route] do
    worker(state, kind, Keyword.get(opts, :on_result, kind), event, opts, fn ->
      run_command(state, kind, args, opts, event)
    end)
  end

  defp execute(
         %{activity: %{revision: rev}} = state,
         %Command{kind: :message_parent, args: [payload]},
         _event
       ) do
    ActivityBinding.report(state, {:message, rev, state.active_command, payload})
    state
  end

  defp execute(state, %Command{kind: :start_activity, args: [type, args], opts: opts}, event) do
    state = ActivityBinding.connect(state, :start)

    worker(state, :start_activity, opts[:on_result], event, opts, fn ->
      ActivityBinding.start(state, type, args, opts)
    end)
  end

  defp execute(state, %Command{kind: kind, args: [target | args], opts: opts}, event)
       when kind in [:signal_activity, :cancel_activity] do
    state = ActivityBinding.connect(state, :existing)
    action = if kind == :signal_activity, do: {:signal, hd(args)}, else: :cancel

    worker(state, kind, opts[:on_result], event, opts, fn ->
      ActivityBinding.control(state, target, action, opts)
    end)
  end

  defp execute(state, %Command{kind: kind, args: [value]}, _event)
       when kind in [:complete_activity, :fail_activity] do
    status = if kind == :complete_activity, do: :completed, else: :failed
    finish_activity(state, {status, value})
  end

  defp execute(state, %Command{kind: :tool_call, args: [identity, args], opts: opts}, event) do
    worker(
      state,
      :tool_call,
      Keyword.fetch!(opts, :on_result),
      event,
      opts,
      fn ->
        Tool.invoke(state, identity, args, service_context(state, event))
      end,
      tool_identity: identity
    )
  end

  defp execute(state, %Command{kind: :tool_rejected, args: [result], opts: opts}, event) do
    worker = %{
      kind: :tool_rejected,
      tag: Keyword.fetch!(opts, :on_result),
      event: event,
      command_id: state.active_command
    }

    receive_result(state, worker, result)
  end

  defp execute(state, %Command{kind: :await_reply, args: [id], opts: opts}, event) do
    if Map.has_key?(state.pending, id), do: raise(ArgumentError, "duplicate pending id")
    timeout = Keyword.get(opts, :timeout, 30_000)

    pending = %{
      id: id,
      kind: :reply,
      status: if(Keyword.get(opts, :foreground, false), do: :foreground, else: :background),
      origin: event,
      on_result: Keyword.get(opts, :on_result, id),
      explicit_on_result: Keyword.has_key?(opts, :on_result),
      deadline:
        if(timeout == :infinity, do: nil, else: System.system_time(:millisecond) + timeout)
    }

    pending = configure_input_wait(state, pending, opts, event)

    ref = make_ref()

    timer =
      if timeout == :infinity,
        do: nil,
        else: Process.send_after(self(), {__MODULE__, ref, :timeout}, timeout)

    worker = %{
      kind: :await_reply,
      pid: nil,
      monitor: nil,
      timer: timer,
      tag: pending.on_result,
      explicit_on_result: pending.explicit_on_result,
      event: event,
      pending_id: id,
      command_id: state.active_command,
      input_wait: Map.has_key?(pending, :input_wait)
    }

    state = %{
      state
      | pending: Map.put(state.pending, id, pending),
        foreground: if(pending.status == :foreground, do: id, else: state.foreground),
        workers: Map.put(state.workers, ref, worker)
    }

    publish_input_wait(state, pending)
  end

  defp execute(state, %Command{kind: :resolve_await, args: [id, result]}, event) do
    case Enum.find(state.workers, fn {_ref, worker} ->
           worker.kind == :await_reply and worker.pending_id == id
         end) do
      nil ->
        state

      {ref, worker} ->
        cancel_timer(worker.timer)
        state = %{state | workers: Map.delete(state.workers, ref)}

        worker =
          if event, do: %{worker | event: inherit_flow_route(event, worker.event)}, else: worker

        receive_result(state, worker, result)
    end
  end

  defp execute(state, %Command{kind: :route_current_input, opts: opts}, event) do
    state =
      case Keyword.get(opts, :suspend) do
        nil -> state
        id -> suspend_pending(state, id)
      end

    if opts[:lifecycle_interrupt], do: state, else: route(state, event)
  end

  defp execute(state, %Command{kind: :dispatch_interrupt}, event),
    do:
      apply_worker_result(
        state,
        %{kind: :route, event: event},
        {:ok, event.routing.route_key, event.routing}
      )

  defp execute(state, %Command{kind: kind, args: [id], opts: opts}, event)
       when kind in [:confirm_pending, :reject_pending, :explain_pending, :resume_pending] do
    pending = Map.fetch!(state.pending, id)

    if kind == :resume_pending and pending.kind == :reply do
      %{
        state
        | pending: Map.put(state.pending, id, %{pending | status: :foreground}),
          foreground: id
      }
    else
      locked =
        pending |> Map.put(:previous_status, pending.status) |> Map.put(:status, :resolving)

      state = %{state | pending: Map.put(state.pending, id, locked)}

      worker(
        state,
        kind,
        pending.on_result,
        event,
        opts,
        fn -> run_pending(state, kind, pending, event, opts) end,
        pending_id: id
      )
    end
  end

  defp run_command(state, :delegate, [id, input], _opts, _event),
    do:
      ActivityMounts.dispatch(
        state.activity_mount_supervisor,
        id,
        state.active_command,
        input,
        nil
      )

  defp run_command(state, :delegate_route, [id], _opts, event) do
    dispatch = %{
      key: event.routing.route_key,
      routing: event.routing,
      memory: Map.get(event, :memory),
      received_at: event.received_at
    }

    ActivityMounts.dispatch(
      state.activity_mount_supervisor,
      id,
      state.active_command,
      event.input,
      dispatch
    )
  end

  defp run_command(_state, :call_actor, [actor, request], opts, _event) do
    GenServer.call(actor, request, Keyword.get(opts, :timeout, 30_000))
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, reason -> {:error, {:actor_exit, reason}}
  end

  defp run_command(state, :propose, [operation, args], opts, event) do
    context =
      state
      |> service_context(event)
      |> Map.put(:external_submission, Keyword.get(opts, :external_submission))

    bridge(state, :propose, [operation, args, context, opts])
  end

  defp run_command(state, kind, [value], opts, event) do
    request =
      case kind do
        :generate ->
          %{
            prompt: value,
            input: Keyword.get(opts, :input, if(event, do: event.input)),
            planning: Keyword.get(opts, :planning, false),
            stream: Keyword.get(opts, :stream, false),
            preview: Keyword.get(opts, :preview, :auto),
            assigns: Keyword.get(opts, :assigns, %{})
          }

        :classify ->
          %{
            input: value,
            choices: Keyword.get(opts, :choices),
            context: Keyword.get(opts, :context)
          }
      end

    binding = Map.get(state.services, kind, Spectre.Server.Services)
    invoke(binding, kind, [request, service_context(state, event), opts])
  end

  defp run_pending(state, kind, pending, event, opts) do
    action =
      Map.fetch!(
        %{
          confirm_pending: :confirm,
          reject_pending: :reject,
          explain_pending: :explain,
          resume_pending: :resume
        },
        kind
      )

    bridge(state, action, [
      pending,
      if(event, do: event.input),
      Map.merge(service_context(state, event), %{
        consent_proof: if(event, do: Map.get(event, :consent_proof)),
        consent_source_digest: if(event, do: Map.get(event, :consent_source_digest))
      }),
      opts
    ])
  end

  defp bridge(%{gam: nil}, _action, _args), do: {:error, :gam_not_configured}

  defp bridge(%{gam: {module, bridge_opts}}, action, args) when is_list(bridge_opts) do
    args = List.update_at(args, -1, &Keyword.put(&1, :bridge_config, bridge_opts))
    apply(module, action, args)
  end

  defp bridge(%{gam: module}, action, args) when is_atom(module), do: apply(module, action, args)

  defp invoke({module, function}, _default, args), do: apply(module, function, args)
  defp invoke(module, function, args) when is_atom(module), do: apply(module, function, args)

  defp service_context(state, event) do
    %{
      agent: state.agent,
      server: state.server,
      runtime: state.runtime_pid,
      session: state.submission_epoch,
      identity: state.identity,
      activity_mount: Keyword.get(state.opts, :activity_mount),
      activity: ActivityBinding.public(state),
      activity_output: ActivityBinding.output_sink(state),
      assigns: state.assigns,
      input: if(event, do: event.input),
      interaction: event_id(event),
      received_at: if(event, do: Map.get(event, :received_at)),
      event_sequence: if(event, do: Map.get(event, :sequence)),
      routing: ActivityMounts.routing(state, event),
      history: state.history,
      memory: if(event, do: Map.get(event, :memory)),
      current_flow: state.current_flow,
      current_scope: state.current_scope,
      command_id: state.active_command,
      options:
        Keyword.drop(state.opts, [
          :agent,
          :server,
          :activity_mount_parent,
          :activity_mount_options,
          :identity,
          :assigns,
          :gam,
          :checkpoint,
          :activity,
          :consumer,
          :submitters,
          :services,
          :name,
          :debug,
          :init_arg,
          :queue_limit,
          :max_steps,
          :worker_timeout,
          :hibernate_after,
          :spawn_opt
        ]),
      consumer: state.consumer
    }
  end

  defp worker(state, kind, tag, event, opts, function, extra \\ []) do
    owner = self()
    ref = make_ref()

    {:ok, pid} =
      Task.Supervisor.start_child(
        Spectre.Server.TaskSupervisor,
        fn -> send(owner, {__MODULE__, ref, :result, function.()}) end
      )

    monitor = Process.monitor(pid)
    timeout = Keyword.get(opts, :timeout, Keyword.get(state.opts, :worker_timeout, 30_000))

    timer =
      if timeout == :infinity,
        do: nil,
        else: Process.send_after(owner, {__MODULE__, ref, :timeout}, timeout)

    worker =
      Map.merge(
        %{
          kind: kind,
          tag: tag,
          event: event,
          pid: pid,
          monitor: monitor,
          timer: timer,
          opts: opts
        },
        Map.new(extra)
      )

    worker = Map.put(worker, :command_id, state.active_command)

    worker =
      if state.activity,
        do: Map.put(worker, :activity_revision, state.activity.revision),
        else: worker

    entry = Map.get(state.outbox, state.active_command, %{})

    worker =
      Map.put(
        worker,
        :explicit_on_result,
        Map.get(entry, :explicit_on_result, Keyword.has_key?(opts, :on_result))
      )

    %{state | workers: Map.put(state.workers, ref, worker)}
  end

  defp finish(%{current: nil} = state) do
    state = flush_memory(state)

    if not :queue.is_empty(state.queue) and not resolving_pending?(state),
      do: send(self(), {__MODULE__, state.control, :pump})

    check_activity_idle(state)
  end

  defp finish(state) do
    id = state.current.id

    busy =
      Enum.any?(state.workers, fn {_ref, worker} ->
        worker.kind != :await_reply and not Map.get(worker, :detached, false) and
          event_id(worker.event) == id
      end)

    if busy do
      state
    else
      if state.opts[:notify_turn_completion], do: notify(state, {:turn_finished, id})
      send(self(), {__MODULE__, state.control, :pump})

      state
      |> flush_memory()
      |> Map.put(:current, nil)
      |> Checkpoint.save()
      |> check_activity_idle()
    end
  end

  defp check_activity_idle(
         %{activity: %{ready: true, paused: false, finishing: false, idle_notified: false}} =
           state
       )
       when map_size(state.workers) == 0 and map_size(state.pending) == 0 and
              map_size(state.outbox) == 0 and map_size(state.inbox) == 0 do
    policy = Keyword.get(state.opts, :activity_idle, :notify)

    if policy != :keep and :queue.is_empty(state.queue) and
         not ActivityBinding.awaiting_children?(state),
       do: activity_idle(state, policy),
       else: state
  end

  defp check_activity_idle(state), do: state

  defp activity_idle(state, :fail), do: finish_activity(state, {:failed, :activity_idle})

  defp activity_idle(state, :notify) do
    ActivityBinding.report(state, {:idle, state.activity.revision})
    put_in(state.activity.idle_notified, true)
  end

  defp flush_memory(state) do
    entries = state.memory_dirty
    state = %{state | memory_dirty: %{}}

    Enum.reduce(entries, state, fn {id, entry}, state ->
      worker(
        %{state | active_command: nil},
        :remember,
        nil,
        entry.event,
        [],
        fn ->
          Spectre.Server.Memory.remember(
            state.agent,
            entry.event.input,
            entry.text,
            service_context(state, entry.event),
            memory_event_id: id
          )
        end,
        detached: true
      )
    end)
  end

  defp pump(%{current: nil} = state) do
    if resolving_pending?(state), do: state, else: pump_next(state)
  end

  defp pump(state), do: state

  defp pump_next(state) do
    case :queue.out(state.queue) do
      {:empty, _} -> state
      {{:value, event}, queue} -> begin_input(%{state | queue: queue}, event)
    end
  end

  defp cancel_current(state) do
    id = event_id(state.current)

    {cancelled, keep} =
      Enum.split_with(state.workers, fn {_ref, worker} ->
        not is_nil(id) and event_id(worker.event) == id and
          worker.kind not in [
            :propose,
            :confirm_pending,
            :explain_pending,
            :resume_pending,
            :pending_lifecycle,
            :remember
          ]
      end)

    keep =
      Enum.map(keep, fn {ref, worker} ->
        {ref,
         if(event_id(worker.event) == id, do: Map.put(worker, :detached, true), else: worker)}
      end)

    Enum.each(cancelled, &stop_cancelled_worker/1)

    notify(state, {:cancelled, id})

    outbox =
      Enum.reduce(cancelled, state.outbox, fn {_ref, worker}, acc ->
        if match?(%{tool_identity: %{retry: :never}}, worker),
          do: acc,
          else: Map.delete(acc, Map.get(worker, :command_id))
      end)

    state =
      Enum.reduce(cancelled, state, fn {_ref, worker}, state ->
        if worker.kind == :await_reply, do: delete_pending(state, worker.pending_id), else: state
      end)

    state = %{state | workers: Map.new(keep), outbox: outbox} |> Checkpoint.save()

    Enum.reduce(cancelled, state, fn {_ref, worker}, current ->
      case worker do
        %{tool_identity: %{retry: :never}} ->
          receive_result(current, worker, tool_failure(worker, :cancelled))

        _ ->
          current
      end
    end)
  end

  defp stop_cancelled_worker({_ref, worker}) do
    if worker.pid, do: Process.exit(worker.pid, :kill)
    if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
    cancel_timer(worker.timer)
  end

  defp suspend_pending(state, id) do
    pending = Map.fetch!(state.pending, id)

    %{
      state
      | pending: Map.put(state.pending, id, %{pending | status: :suspended}),
        foreground: if(state.foreground == id, do: nil, else: state.foreground)
    }
  end

  defp delete_pending(state, id) do
    with %{presentation: %{ref: ref}} <- state.pending[id],
         do: ActivityBinding.report(state, {:closed, ref})

    with %{input_wait: %{id: ref}} <- state.pending[id],
         do: ActivityBinding.report(state, {:closed_input, ref})

    state = cancel_pending_timer(state, id)
    state = cancel_close_timer(state, id)

    %{
      state
      | pending: Map.delete(state.pending, id),
        foreground: if(state.foreground == id, do: nil, else: state.foreground)
    }
  end

  defp arm_pending_timer(state, %{kind: :consent, expires_at: deadline} = pending)
       when is_integer(deadline) do
    state = cancel_pending_timer(state, pending.id)
    ref = make_ref()

    timer =
      Process.send_after(
        self(),
        {__MODULE__, ref, :expire_pending, pending.id},
        max(0, deadline - System.system_time(:millisecond))
      )

    entry = %{id: pending.id, revision: Map.get(pending, :revision, 1), timer: timer}
    %{state | pending_timers: Map.put(state.pending_timers, ref, entry)}
  end

  defp arm_pending_timer(state, _pending), do: state

  defp cancel_pending_timer(state, id) do
    {cancelled, keep} =
      Enum.split_with(state.pending_timers, fn {_ref, entry} -> entry.id == id end)

    Enum.each(cancelled, fn {_ref, entry} -> cancel_timer(entry.timer) end)
    %{state | pending_timers: Map.new(keep)}
  end

  defp expire_pending(state, id, revision) do
    case Map.get(state.pending, id) do
      %{status: status} when status in [:resolving, :uncertain] ->
        state

      %{kind: :consent, expires_at: deadline} = pending when is_integer(deadline) ->
        if Map.get(pending, :revision, 1) == revision and
             deadline <= System.system_time(:millisecond) do
          expire_current_pending(state, pending, revision)
        else
          state
        end

      _ ->
        state
    end
  end

  defp expire_current_pending(state, pending, revision) do
    if PendingLifecycle.configured?(state) do
      command = %Command{
        kind: :close_pending,
        args: [pending.id],
        opts: [reason: :consent_expired, if_revision: revision]
      }

      enqueue_runtime_commands(state, [command], pending.origin, %{
        expiry_result: pending.on_result
      })
    else
      worker = %{
        kind: :consent_expiry,
        tag: pending.on_result,
        event: pending.origin,
        pending_id: pending.id
      }

      event_id = "consent-expired:" <> ExGAM.Canonical.Value.digest!({pending.id, revision})
      receive_result(state, worker, {:consent, :expired}, event_id)
    end
  end

  defp execute_entry(state, id, %{tool_contract_changed: true} = entry),
    do: recover_changed_tool(state, id, entry)

  defp execute_entry(state, id, entry) do
    if lifecycle_entry?(state, entry),
      do: execute_lifecycle_entry(state, id, entry),
      else: execute_regular_entry(state, id, entry)
  end

  defp enqueue_runtime_commands(state, commands, event, extra \\ %{}) do
    entries =
      Enum.map(commands, fn command ->
        {Spectre.Identity.uuid7(),
         Map.merge(%{command: command, event: event, execution_started: false}, extra)}
      end)

    state = %{state | outbox: Map.merge(state.outbox, Map.new(entries))} |> Checkpoint.save()
    execute_entries(state, entries)
  end

  defp execute_entries(%{activity: %{finishing: true}} = state, _entries), do: state
  defp execute_entries(state, []), do: state

  defp execute_entries(state, [{id, entry} | remaining]) do
    case expired_schedule(state, [entry.command]) do
      nil ->
        execute_current_entry(state, id, entry, remaining)

      pending ->
        ids = [id | Enum.map(remaining, &elem(&1, 0))]
        state = %{state | outbox: Map.drop(state.outbox, ids)} |> Checkpoint.save()

        command = %Command{
          kind: :close_pending,
          args: [pending.id],
          opts: [
            reason: :deadline_elapsed,
            if_revision: Map.get(pending, :revision, 1),
            if_schedule: pending.close_schedule.command_id
          ]
        }

        enqueue_runtime_commands(state, [command], entry.event, %{
          expiry_result: pending.on_result,
          policy_closed: true
        })
    end
  end

  defp execute_current_entry(state, id, entry, remaining) do
    if lifecycle_entry?(state, entry) do
      {state, entry} = block_lifecycle_following(state, id, entry, remaining)
      execute_lifecycle_entry(state, id, entry)
    else
      state = execute_entry(state, id, entry)
      execute_entries(state, remaining)
    end
  end

  defp block_lifecycle_following(state, id, entry, remaining) do
    continuation = PendingLifecycle.continuation(entry.command)

    following =
      if continuation,
        do: [
          {Spectre.Identity.uuid7(),
           %{
             command: continuation,
             event: entry.event,
             lifecycle_authorized: true,
             execution_started: false
           }}
          | remaining
        ],
        else: remaining

    blocked =
      Map.new(following, fn {next_id, next} -> {next_id, Map.put(next, :blocked_by, id)} end)

    entry = Map.put(entry, :following, Enum.map(following, &elem(&1, 0)))
    outbox = state.outbox |> Map.merge(blocked) |> Map.put(id, entry)
    {%{state | outbox: outbox} |> Checkpoint.save(), entry}
  end

  defp lifecycle_entry?(state, entry),
    do:
      not Map.get(entry, :lifecycle_authorized, false) and
        PendingLifecycle.command?(state, entry.command)

  defp execute_lifecycle_entry(state, id, %{lifecycle: lifecycle} = entry) do
    worker(
      %{state | active_command: id},
      :pending_lifecycle,
      id,
      entry.event,
      [],
      fn ->
        bridge(state, :record_lifecycle, [
          lifecycle.event,
          service_context(state, entry.event),
          []
        ])
      end,
      lifecycle_event_id: lifecycle.event.id
    )
    |> Map.put(:active_command, nil)
  end

  defp execute_lifecycle_entry(state, id, entry) do
    case PendingLifecycle.prepare(state, id, entry) do
      {:ok, lifecycle} ->
        entry = Map.put(entry, :lifecycle, lifecycle)
        state = %{state | outbox: Map.put(state.outbox, id, entry)} |> Checkpoint.save()
        execute_lifecycle_entry(state, id, entry)

      {:ignored, result} ->
        complete_lifecycle(state, id, entry, result)

      {:error, reason} ->
        reject_lifecycle_start(state, id, entry, reason)
    end
  end

  defp reject_lifecycle_start(state, id, entry, reason) do
    cancelled = [id | Map.get(entry, :following, [])]
    state = %{state | outbox: Map.drop(state.outbox, cancelled)} |> Checkpoint.save()
    lifecycle_error(state, entry, reason)
  end

  defp lifecycle_result(state, worker, result) do
    case Map.get(state.outbox, worker.command_id) do
      %{lifecycle: lifecycle} = entry ->
        cond do
          Map.get(worker, :lifecycle_event_id) != lifecycle.event.id ->
            state

          PendingLifecycle.receipt?(lifecycle, result) ->
            acquire_lifecycle_receipt(state, worker.command_id, entry, result)

          true ->
            lifecycle_error(state, entry, {:recording_failed, result})
        end

      _ ->
        state
    end
  end

  defp acquire_lifecycle_receipt(
         state,
         id,
         %{lifecycle: %{stage: :requested}} = entry,
         {:lifecycle_recorded, receipt}
       ) do
    {state, lifecycle, _report} = PendingLifecycle.apply_transition(state, entry.lifecycle)
    state = cleanup_lifecycle_transition(state, lifecycle)
    entry = %{entry | lifecycle: Map.put(lifecycle, :requested_receipt, receipt)}
    state = %{state | outbox: Map.put(state.outbox, id, entry)} |> Checkpoint.save()
    state = reconcile_close_timers(state)
    execute_lifecycle_entry(state, id, entry)
  end

  defp acquire_lifecycle_receipt(state, id, entry, {:lifecycle_recorded, receipt}),
    do:
      complete_lifecycle(
        state,
        id,
        entry,
        Map.put(entry.lifecycle.event, :evidence_refs, receipt.evidence_refs)
      )

  defp complete_lifecycle(state, id, entry, result) do
    completion =
      entry
      |> Map.take([:command, :event, :following, :expiry_result, :policy_closed])
      |> Map.merge(%{kind: :lifecycle_completion, tag: :pending_lifecycle, command_id: id})

    inbox = Map.put(state.inbox, id, %{worker: completion, result: {:pending_lifecycle, result}})
    state = %{state | outbox: Map.delete(state.outbox, id), inbox: inbox} |> Checkpoint.save()

    state =
      worker_result(%{state | processing_result: id}, completion, {:pending_lifecycle, result})

    state |> acquire_result() |> Checkpoint.save() |> reconcile_close_timers()
  end

  defp lifecycle_callback(state, %{expiry_result: tag, policy_closed: true} = entry, %{
         status: :applied
       }),
       do: conversation(state, :handle_result, [tag, {:consent, :closed_by_policy}], entry.event)

  defp lifecycle_callback(state, %{expiry_result: tag} = entry, %{status: :applied}),
    do: conversation(state, :handle_result, [tag, {:consent, :expired}], entry.event)

  defp lifecycle_callback(state, entry, result) do
    tag = Keyword.get(entry.command.opts, :on_result, :pending_lifecycle)
    conversation(state, :handle_result, [tag, {:pending_lifecycle, result}], entry.event)
  end

  defp cleanup_lifecycle_transition(state, %{
         event: %{kind: :close, status: :applied, pending_id: id}
       }) do
    {closed, keep} =
      Enum.split_with(state.workers, fn {_ref, worker} ->
        worker.kind == :await_reply and Map.get(worker, :pending_id) == id
      end)

    Enum.each(closed, fn {_ref, worker} -> cancel_timer(worker.timer) end)

    outbox =
      Enum.reduce(closed, state.outbox, fn {_ref, worker}, acc ->
        Map.delete(acc, worker.command_id)
      end)

    %{state | workers: Map.new(keep), outbox: outbox}
    |> cancel_pending_timer(id)
    |> cancel_close_timer(id)
  end

  defp cleanup_lifecycle_transition(state, _lifecycle), do: state

  defp lifecycle_error(state, entry, reason) do
    notify(state, {:pending_lifecycle_error, event_id(entry.event), reason})
    tag = Keyword.get(entry.command.opts, :on_result, :pending_lifecycle)

    conversation(
      state,
      :handle_result,
      [tag, {:error, {:pending_lifecycle, reason}}],
      entry.event
    )
  end

  defp timed_close(state, timer, id \\ Spectre.Identity.uuid7()) do
    if Map.has_key?(state.outbox, id) or Map.has_key?(state.inbox, id) or
         Map.has_key?(state.seen_events, id),
       do: state,
       else: enqueue_timed_close(state, timer, id)
  end

  defp enqueue_timed_close(state, timer, id) do
    command = %Command{
      kind: :close_pending,
      args: [timer.id],
      opts: [
        reason: timer.reason,
        policy_ref: timer.policy_ref,
        if_revision: timer.revision,
        deadline: timer.deadline,
        source: %{schedule_id: timer.schedule_id}
      ]
    }

    entry = %{command: command, event: nil, execution_started: false}

    case Enum.find(state.outbox, fn {_id, existing} ->
           get_in(existing, [:lifecycle, :requested, :pending_id]) == timer.id
         end) do
      nil ->
        state = %{state | outbox: Map.put(state.outbox, id, entry)} |> Checkpoint.save()
        execute_lifecycle_entry(state, id, entry)

      {active_id, active} ->
        active = Map.update(active, :following, [id], &(&1 ++ [id]))

        outbox =
          state.outbox
          |> Map.put(active_id, active)
          |> Map.put(
            id,
            entry |> Map.put(:blocked_by, active_id) |> Map.put(:lifecycle_independent, true)
          )

        %{state | outbox: outbox} |> Checkpoint.save()
    end
  end

  defp reconcile_close_timers(state) do
    state =
      Enum.reduce(state.close_timers, state, fn {_ref, timer}, state ->
        if get_in(state.pending, [timer.id, :close_schedule, :command_id]) != timer.schedule_id,
          do: cancel_close_timer(state, timer.id),
          else: state
      end)

    Enum.reduce(state.pending, state, fn {_id, pending}, state ->
      arm_close_timer(state, pending)
    end)
  end

  defp arm_close_timer(state, %{close_schedule: %{fired: true}}), do: state
  defp arm_close_timer(state, %{close_schedule: %{timer_owner: :application}}), do: state

  defp arm_close_timer(state, %{close_schedule: schedule} = pending) do
    active =
      Enum.any?(state.close_timers, fn {_ref, timer} ->
        timer.schedule_id == schedule.command_id and not timer.cancelled
      end)

    if active or PendingLifecycle.active?(state, pending.id) do
      state
    else
      ref = make_ref()

      timer_ref =
        Process.send_after(
          self(),
          {__MODULE__, ref, :close_pending},
          max(0, schedule.deadline - System.system_time(:millisecond))
        )

      timer = %{
        id: pending.id,
        schedule_id: schedule.command_id,
        revision: schedule.revision,
        deadline: schedule.deadline,
        reason: schedule.reason,
        policy_ref: schedule.policy_ref,
        timer: timer_ref,
        cancelled: false,
        created_at: System.monotonic_time()
      }

      %{state | close_timers: Map.put(state.close_timers, ref, timer)}
    end
  end

  defp arm_close_timer(state, _pending), do: state

  defp cancel_close_timer(state, id) do
    timers =
      Map.new(state.close_timers, fn {ref, timer} ->
        if timer.id == id do
          cancel_timer(timer.timer)
          {ref, %{timer | timer: nil, cancelled: true}}
        else
          {ref, timer}
        end
      end)

    {cancelled, active} = Enum.split_with(timers, fn {_ref, timer} -> timer.cancelled end)

    retained =
      cancelled
      |> Enum.sort_by(fn {_ref, value} -> value.created_at end)
      |> Enum.take(-256)
      |> Kernel.++(active)
      |> Map.new()

    %{state | close_timers: retained}
  end

  defp execute_regular_entry(state, id, entry) do
    if domain_reset_command?(state, id) do
      state
    else
      state = mark_execution_started(state, id, entry)

      if domain_reset_command?(state, id),
        do: state,
        else: execute_acquired_entry(state, id, entry)
    end
  end

  defp domain_reset_command?(state, id),
    do: match?(%{blocked_by: {:domain_reset, _}}, Map.get(state.outbox, id))

  defp execute_acquired_entry(state, id, entry) do
    state = execute(%{state | active_command: id}, entry.command, entry.event)

    outstanding? =
      Enum.any?(state.workers, fn {_ref, worker} -> Map.get(worker, :command_id) == id end)

    state = %{state | active_command: nil}

    if outstanding?,
      do: state,
      else: %{state | outbox: Map.delete(state.outbox, id)} |> Checkpoint.save()
  end

  defp mark_execution_started(state, id, entry) do
    if (governed?(entry.command.kind) and not local_reply_resume?(state, entry)) or
         Tool.never?(entry.command) or
         entry.command.kind in [:delegate, :delegate_route, :start_activity] do
      entry = Map.put(entry, :execution_started, true)
      %{state | outbox: Map.put(state.outbox, id, entry)} |> Checkpoint.save()
    else
      state
    end
  end

  defp local_reply_resume?(state, %{command: %{kind: :resume_pending, args: [id]}}),
    do: match?(%{kind: :reply}, Map.get(state.pending, id))

  defp local_reply_resume?(_state, _entry), do: false

  defp activity_show_ref(%{show: %{primary: %{act: %{ref: ref}}}}), do: ref
  defp activity_show_ref(_data), do: nil

  defp receive_result(state, worker, result, result_id \\ nil)

  defp receive_result(
         %{activity: %{revision: revision}} = state,
         %{activity_revision: old} = worker,
         result,
         _id
       )
       when revision != old do
    state = %{state | outbox: Map.delete(state.outbox, worker.command_id)} |> Checkpoint.save()

    case result do
      {:governed, %{act: act, outcome: %{status: status}}}
      when not is_nil(act) and status != :ambiguous ->
        release_superseded_journal(state, worker)
        conversation(state, :handle_signal, [{:effect, result}], nil)

      {:governed, %{act: act}} when not is_nil(act) ->
        conversation(state, :handle_signal, [{:effect, result}], nil)

      {:pending, data} ->
        ActivityBinding.report(state, {:close_stale, activity_show_ref(data)})
        state

      _ ->
        state
    end
  end

  defp receive_result(state, %{kind: :pending_lifecycle} = worker, result, _result_id),
    do: lifecycle_result(state, worker, result)

  defp receive_result(state, %{kind: :resolve_delivery} = worker, result, _result_id) do
    complete_delivery(state, worker, result)
  end

  defp receive_result(state, %{kind: :remember} = worker, result, _result_id) do
    state = %{state | outbox: Map.delete(state.outbox, Map.get(worker, :command_id))}
    state = worker_result(state, worker, result)
    Checkpoint.save(state)
  end

  defp receive_result(state, %{kind: :release_command} = worker, result, _result_id),
    do: worker_result(state, worker, result)

  defp receive_result(
         state,
         %{recovered: true, kind: kind} = worker,
         {:error, reason},
         _result_id
       )
       when kind in [:propose, :confirm_pending, :explain_pending, :resume_pending],
       do: uncertain_governed(state, nil, worker, {:reconciliation_unavailable, reason})

  defp receive_result(
         state,
         %{uncertain: true, kind: kind} = worker,
         {:error, reason},
         _result_id
       )
       when kind in [:propose, :confirm_pending, :explain_pending, :resume_pending],
       do: uncertain_governed(state, nil, worker, {:reconciliation_unavailable, reason})

  defp receive_result(state, worker, result, result_id) do
    source = Map.get(state.outbox, Map.get(worker, :command_id), %{})
    worker = Map.put_new(worker, :explicit_on_result, Map.get(source, :explicit_on_result, false))
    fallback_id = Map.get(worker, :command_id) || result_id || Spectre.Identity.uuid7()
    id = Delivery.result_key(result, fallback_id)
    worker = if result_id, do: Map.put(worker, :external_event_id, result_id), else: worker

    if Map.has_key?(state.seen_events, id) or
         Operations.seen_result?(state, Map.get(worker, :command_id), id) or
         settled_worker_result?(state, worker, result) do
      %{state | outbox: Map.delete(state.outbox, Map.get(worker, :command_id))}
      |> Checkpoint.save()
    else
      acquire_worker_result(state, worker, result, id)
    end
  end

  defp settled_worker_result?(state, %{command_id: id, kind: kind}, {:governed, _})
       when is_binary(id) do
    governed?(kind) and not Map.has_key?(state.outbox, id) and
      not Map.has_key?(state.operations, id)
  end

  defp settled_worker_result?(_state, _worker, _result), do: false

  defp acquire_worker_result(state, worker, result, id) do
    recorded = Operations.record(state, worker, result)

    safe_worker =
      Map.take(worker, [
        :explicit_on_result,
        :kind,
        :tag,
        :event,
        :pending_id,
        :command_id,
        :opts,
        :recovered,
        :uncertain,
        :external_event_id,
        :tool_identity
      ])

    case stage_worker_result(recorded, safe_worker, result, id) do
      {:deferred, reason} ->
        uncertain_governed(state, nil, worker, {:result_not_acquired, Tool.bounded(reason)})

      {staged, acquired_result} ->
        staged = Checkpoint.save(staged)
        staged = worker_result(%{staged | processing_result: id}, safe_worker, acquired_result)
        staged = staged |> acquire_result() |> Checkpoint.save()
        release_worker_journal(staged, worker)
    end
  end

  defp stage_worker_result(state, worker, result, id) do
    staged = %{
      state
      | outbox: Map.delete(state.outbox, Map.get(worker, :command_id)),
        inbox: Map.put(state.inbox, id, %{worker: worker, result: result})
    }

    validation =
      if map_size(state.tool_bindings) > 0, do: Checkpoint.validate_state(staged), else: :ok

    case {worker.kind, validation} do
      {kind, {:error, reason}} when kind in [:tool_call, :tool_rejected] ->
        replace_unportable_result(staged, worker, id, :tool_result_not_portable, reason)

      {kind, {:error, reason}}
      when kind in [:generate, :classify, :call_actor, :prepare_input] ->
        if map_size(state.tool_bindings) > 0,
          do: replace_unportable_result(staged, worker, id, :service_result_not_portable, reason),
          else: {staged, result}

      {kind, {:error, reason}}
      when kind in [:propose, :confirm_pending, :explain_pending, :resume_pending] ->
        if map_size(state.tool_bindings) > 0, do: {:deferred, reason}, else: {staged, result}

      _ ->
        {staged, result}
    end
  end

  defp replace_unportable_result(state, worker, id, type, reason) do
    replacement = tool_failure(worker, {type, Tool.bounded(reason)})

    {%{state | inbox: Map.put(state.inbox, id, %{worker: worker, result: replacement})},
     replacement}
  end

  defp tool_failure(%{tool_identity: %{retry: :never} = identity} = worker, reason),
    do: Tool.unknown(identity, worker.command_id, reason)

  defp tool_failure(%{kind: kind} = worker, reason) when kind in [:delegate, :delegate_route],
    do: {:activity_mount_unknown, %{command_id: Map.get(worker, :command_id), reason: reason}}

  defp tool_failure(%{kind: :await_reply, input_wait: true}, :timeout), do: {:error, :expired}

  defp tool_failure(%{kind: :start_activity}, :timeout),
    do: {:error, :activity_start_outcome_unknown}

  defp tool_failure(%{kind: kind}, :timeout) when kind in [:signal_activity, :cancel_activity],
    do: {:error, :activity_control_outcome_unknown}

  defp tool_failure(_worker, reason), do: {:error, reason}

  defp complete_delivery(state, worker, {:governed, _} = result) do
    id = Delivery.result_key(result, worker.external_event_id)

    command_id =
      case worker.delivery_tag do
        {:command, command_id} -> command_id
        _ -> nil
      end

    if Map.has_key?(state.seen_events, id) or Operations.seen_result?(state, command_id, id) do
      GenServer.reply(worker.reply_to, :ok)
      state
    else
      deliver_registered_result(state, worker, result)
    end
  end

  defp complete_delivery(state, worker, {:error, reason}) do
    GenServer.reply(worker.reply_to, {:error, reason})
    state
  end

  defp complete_delivery(state, worker, _invalid) do
    GenServer.reply(worker.reply_to, {:error, :invalid_result_resolution})
    state
  end

  defp deliver_registered_result(state, %{delivery_tag: {:pending, _}} = worker, result),
    do: deliver_resolved(state, worker, result)

  defp deliver_registered_result(
         state,
         %{delivery_tag: {:command, id}} = worker,
         {:governed, %{act: act}} = result
       ) do
    cond do
      Map.has_key?(state.operations, id) ->
        case Operations.matching(state, id, act) do
          :ok -> deliver_resolved(state, worker, result)
          {:error, reason} -> reject_delivery(state, worker, reason)
        end

      Map.get(worker, :command_verified, false) ->
        deliver_resolved(state, worker, result)

      Map.has_key?(state.outbox, id) ->
        verify_command_delivery(state, worker, result, id)

      true ->
        reject_delivery(state, worker, :unknown_command_continuation)
    end
  end

  defp deliver_registered_result(state, worker, _result) do
    GenServer.reply(worker.reply_to, {:error, :unregistered_governed_continuation})
    state
  end

  defp verify_command_delivery(state, worker, result, id) do
    {:ok, reference} = Spectre.Server.GAM.result_reference(result)

    worker(
      state,
      :resolve_delivery,
      nil,
      nil,
      [],
      fn ->
        bridge(state, :resolve_command_result, [id, reference, service_context(state, nil), []])
      end,
      reply_to: worker.reply_to,
      delivery_tag: worker.delivery_tag,
      external_event_id: worker.external_event_id,
      command_verified: true
    )
  end

  defp reject_delivery(state, worker, reason) do
    GenServer.reply(worker.reply_to, {:error, reason})
    state
  end

  defp release_worker_journal(state, worker) do
    if governed?(worker.kind),
      do: release_command_journal(state, Map.get(worker, :command_id)),
      else: state
  end

  defp release_superseded_journal(%{gam: {Managed, opts}} = state, %{command_id: id}) do
    # The Domain has recorded the effect and the Activity checkpoint no longer
    # references this command. Cleanup can finish after the Activity exits.
    context = %{activity: ActivityBinding.public(state)}

    Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
      Managed.release_command(id, context, bridge_config: opts)
    end)
  end

  defp release_command_journal(state, nil), do: state

  defp release_command_journal(state, id) do
    module =
      case state.gam do
        {module, _opts} -> module
        module -> module
      end

    if is_atom(module) and not is_nil(module) and Code.ensure_loaded?(module) and
         function_exported?(module, :release_command, 3) do
      worker(
        %{state | active_command: nil},
        :release_command,
        nil,
        nil,
        [],
        fn ->
          bridge(state, :release_command, [id, service_context(state, nil), []])
        end,
        detached: true
      )
    else
      state
    end
  end

  defp deliver_resolved(state, worker, result) do
    with :ok <- Delivery.matching_pending(state, worker.delivery_tag, result),
         {:ok, continuation} <- delivery_worker(state, worker.delivery_tag) do
      state = retire_delivered_worker(state, continuation)
      state = receive_result(state, continuation, result)
      GenServer.reply(worker.reply_to, :ok)
      state
    else
      {:error, reason} ->
        GenServer.reply(worker.reply_to, {:error, reason})
        state
    end
  end

  defp acquire_result(%{processing_result: nil} = state), do: state

  defp acquire_result(state) do
    id = state.processing_result
    entry = Map.get(state.inbox, id)
    external_id = get_in(state.inbox, [id, :worker, :external_event_id])

    state = %{state | inbox: Map.delete(state.inbox, id), processing_result: nil}
    state = Inbox.mark_seen(state, id)
    state = if external_id, do: Inbox.mark_seen(state, external_id), else: state
    release_lifecycle_following(state, entry)
  end

  defp release_lifecycle_following(state, %{
         worker: %{kind: :lifecycle_completion} = worker,
         result: {:pending_lifecycle, result}
       }) do
    ids = Map.get(worker, :following, [])

    following =
      for id <- ids,
          entry = Map.get(state.outbox, id),
          not is_nil(entry),
          result.status == :applied or Map.get(entry, :lifecycle_independent, false),
          do: {id, Map.delete(entry, :blocked_by)}

    outbox = state.outbox |> Map.drop(ids) |> Map.merge(Map.new(following))
    %{state | outbox: outbox, released_commands: state.released_commands ++ following}
  end

  defp release_lifecycle_following(state, _entry), do: state

  defp recover(state) do
    state = restore_consent_events(state)
    state = Enum.reduce(state.inbox, state, &recover_inbox_entry/2)
    state = Enum.reduce(state.outbox, state, &recover_outbox_entry/2)
    state = apply_deferred_approval(state, Map.get(state.pending, state.foreground))

    state =
      Enum.reduce(state.pending, state, fn {_id, pending}, state ->
        arm_pending_timer(state, pending)
      end)

    state |> reconcile_close_timers() |> recover_current()
  end

  defp restore_consent_events(%{gam_reattached: true} = state) do
    case managed_call(state, :consent_events, []) do
      proofs when is_map(proofs) and map_size(proofs) > 0 ->
        queue = state.queue |> :queue.to_list() |> Enum.map(&restore_consent(&1, proofs))

        outbox =
          Map.new(state.outbox, fn
            {id, %{event: event} = entry} ->
              {id, %{entry | event: restore_consent(event, proofs)}}

            entry ->
              entry
          end)

        %{
          state
          | current: restore_consent(state.current, proofs),
            queue: :queue.from_list(queue),
            outbox: outbox
        }

      _ ->
        state
    end
  end

  defp restore_consent_events(state), do: state

  defp restore_consent(%{id: id} = event, proofs) when is_map_key(proofs, id),
    do: Map.put(event, :consent_proof, Map.fetch!(proofs, id))

  defp restore_consent(event, _proofs), do: event

  defp recover_inbox_entry({id, entry}, state) do
    worker = Map.put(entry.worker, :recovered, true)
    state = worker_result(%{state | processing_result: id}, worker, entry.result)
    state = state |> acquire_result() |> Checkpoint.save()
    release_worker_journal(state, entry.worker)
  end

  defp recover_outbox_entry({id, entry}, state) do
    cond do
      recovery_blocked?(state, id, entry) ->
        state

      Map.get(entry, :tool_contract_changed) == true ->
        recover_changed_tool(state, id, entry)

      Map.has_key?(entry, :lifecycle) ->
        execute_lifecycle_entry(state, id, entry)

      entry.command.kind == :await_reply ->
        recover_reply_wait(state, id, entry)

      replayable_entry?(state, entry) ->
        execute_entries(state, [{id, entry}])

      true ->
        recover_started_entry(state, id, entry)
    end
  end

  @spec recover_started_entry(map(), binary(), map()) :: map()
  defp recover_started_entry(state, id, entry) do
    cond do
      entry.command.kind == :start_activity ->
        recover_activity_start(state, id, entry)

      entry.command.kind in [:delegate, :delegate_route] ->
        worker = %{
          kind: :delegate,
          tag: Keyword.get(entry.command.opts, :on_result, :delegate),
          event: entry.event,
          command_id: id
        }

        receive_result(
          state,
          worker,
          {:activity_mount_unknown, %{command_id: id, reason: :interrupted}}
        )

      Tool.never?(entry.command) ->
        [identity, _args] = entry.command.args

        worker = %{
          kind: :tool_call,
          tag: Keyword.fetch!(entry.command.opts, :on_result),
          event: entry.event,
          command_id: id,
          tool_identity: identity
        }

        receive_result(state, worker, Tool.unknown(identity, id, :interrupted))

      entry.command.kind in [:propose, :confirm_pending, :explain_pending, :resume_pending] ->
        recover_governed(state, id, entry)

      true ->
        execute_entry(state, id, entry)
    end
  end

  defp recover_activity_start(state, id, entry) do
    opts = entry.command.opts
    state = ActivityBinding.connect(state, :existing)

    case state.activity_connection do
      {coordinator, _generation} when is_pid(coordinator) ->
        worker(
          %{state | active_command: id},
          :start_activity,
          opts[:on_result],
          entry.event,
          opts,
          fn -> Activities.recover_start(coordinator, id, opts[:as]) end
        )
        |> Map.put(:active_command, nil)

      _ ->
        command = %{
          kind: :start_activity,
          tag: opts[:on_result],
          event: entry.event,
          command_id: id
        }

        receive_result(state, command, {:error, :activity_start_outcome_unknown})
    end
  end

  defp recover_changed_tool(
         state,
         id,
         %{command: %{kind: :propose}, execution_started: started} = entry
       )
       when started != false do
    notify(state, {:tool_contract_changed, id, :reconciliation_required})
    recover_governed(state, id, entry)
  end

  defp recover_changed_tool(state, id, %{command: %{kind: :propose}} = entry)
       when not is_map_key(entry, :execution_started) do
    notify(state, {:tool_contract_changed, id, :reconciliation_required})
    recover_governed(state, id, entry)
  end

  defp recover_changed_tool(state, id, entry) do
    command = entry.command

    worker = %{
      kind: :tool_rejected,
      tag: Keyword.fetch!(command.opts, :on_result),
      event: entry.event,
      command_id: id
    }

    result =
      case command do
        %Command{kind: :tool_call, args: [%{retry: :never} = identity, _]} ->
          Tool.unknown(identity, id, :tool_contract_changed)

        _ ->
          {:error, :tool_contract_changed}
      end

    receive_result(state, worker, result)
  end

  defp recovery_blocked?(state, id, entry),
    do: Map.has_key?(entry, :blocked_by) or active_command?(state, id)

  defp replayable_entry?(state, entry),
    do: local_reply_resume?(state, entry) or Map.get(entry, :execution_started) == false

  defp active_command?(state, id),
    do: Enum.any?(state.workers, fn {_ref, worker} -> Map.get(worker, :command_id) == id end)

  defp recover_reply_wait(state, id, entry) do
    [pending_id] = entry.command.args

    case Map.fetch(state.pending, pending_id) do
      {:ok, pending} -> restore_await(state, id, pending)
      :error -> execute_entry(state, id, entry)
    end
  end

  defp recover_current(%{current: nil} = state) do
    send(self(), {__MODULE__, state.control, :pump})
    state
  end

  defp recover_current(state) do
    id = state.current.id
    outstanding = Enum.any?(state.workers, fn {_ref, worker} -> event_id(worker.event) == id end)
    if outstanding, do: state, else: recover_idle_current(state, Map.get(state.current, :phase))
  end

  defp recover_idle_current(state, :commands), do: finish(state)
  defp recover_idle_current(state, _phase), do: start_input_preparation(state, state.current)

  defp start_input_preparation(state, %{activity_mount_dispatch: _} = event),
    do: prepared_input(state, event)

  defp start_input_preparation(state, %{target_activity: _} = event),
    do: prepared_input(state, event)

  defp start_input_preparation(state, event) do
    worker(state, :prepare_input, nil, event, [], fn -> prepare_input_result(state, event) end)
  end

  defp prepare_input_result(state, event) do
    with {:ok, input} <- Spectre.Server.Router.prepare_input(state.agent, event.input),
         {:ok, memory} <-
           Spectre.Server.Memory.recall(state.agent, input, service_context(state, event), []) do
      {:ok, input, memory}
    end
  end

  defp recover_governed(state, id, entry) do
    if recoverable_bridge?(state.gam) do
      start_governed_recovery(state, id, entry)
    else
      # Missing receipts cannot establish absence of an external effect.
      notify(state, {:recovery_required, id, entry.command.kind})
      state
    end
  end

  defp recoverable_bridge?({module, _opts}), do: recoverable_bridge?(module)

  defp recoverable_bridge?(module) do
    is_atom(module) and not is_nil(module) and Code.ensure_loaded?(module) and
      function_exported?(module, :recover_command, 3)
  end

  defp start_governed_recovery(state, id, entry) do
    {tag, extra} = recovery_continuation(state, entry)
    extra = Keyword.put(extra, :recovered, true)
    state = %{state | active_command: id}

    state =
      worker(
        state,
        entry.command.kind,
        tag,
        entry.event,
        entry.command.opts,
        fn ->
          bridge(state, :recover_command, [
            id,
            service_context(state, entry.event),
            entry.command.opts
          ])
        end,
        extra
      )

    %{state | active_command: nil}
  end

  defp recovery_continuation(state, %{command: command}) do
    pending_id =
      case {command.kind, command.args} do
        {kind, [pending_id]}
        when kind in [
               :await_reply,
               :confirm_pending,
               :reject_pending,
               :explain_pending,
               :resume_pending
             ] ->
          pending_id

        _ ->
          nil
      end

    tag =
      case Map.get(state.pending, pending_id) do
        %{on_result: on_result} -> on_result
        _ -> Keyword.get(command.opts, :on_result, command.kind)
      end

    {tag, if(pending_id, do: [pending_id: pending_id], else: [])}
  end

  defp restore_await(state, command_id, pending) do
    ref = make_ref()

    timer =
      case pending.deadline do
        nil ->
          nil

        deadline ->
          Process.send_after(
            self(),
            {__MODULE__, ref, :timeout},
            max(0, deadline - System.system_time(:millisecond))
          )
      end

    worker = %{
      kind: :await_reply,
      pid: nil,
      monitor: nil,
      timer: timer,
      tag: pending.on_result,
      event: pending.origin,
      pending_id: pending.id,
      command_id: command_id,
      input_wait: Map.has_key?(pending, :input_wait)
    }

    %{state | workers: Map.put(state.workers, ref, worker)}
  end

  defp delivery_worker(state, {:command, id}) do
    case Operations.continuation(state, id) do
      {:ok, worker} -> {:ok, worker}
      {:error, _} -> outbox_continuation(state, id)
    end
  end

  defp delivery_worker(state, {:pending, id}) do
    case Map.fetch(state.pending, id) do
      {:ok, pending} ->
        pending_delivery_worker(state, pending)

      :error ->
        {:error, :unknown_pending_continuation}
    end
  end

  defp delivery_worker(_state, tag), do: {:ok, %{kind: :delivery, tag: tag, event: nil}}

  defp pending_delivery_worker(state, pending) do
    workers =
      for {_ref, worker} <- state.workers,
          Map.get(worker, :pending_id) == pending.id,
          do: worker

    commands =
      for {id, %{command: command}} <- state.outbox,
          governed?(command.kind) and command.args == [pending.id],
          do: id

    select_pending_continuation(state, pending, workers, commands)
  end

  defp select_pending_continuation(_state, _pending, [worker], []), do: {:ok, worker}

  defp select_pending_continuation(_state, _pending, [%{command_id: id} = worker], [id]),
    do: {:ok, worker}

  defp select_pending_continuation(state, pending, [], commands) do
    case commands do
      [id] ->
        outbox_continuation(state, id)

      [] ->
        {:ok,
         %{kind: :delivery, tag: pending.on_result, event: pending.origin, pending_id: pending.id}}

      _ ->
        {:error, :ambiguous_pending_continuation}
    end
  end

  defp select_pending_continuation(_state, _pending, _workers, _commands),
    do: {:error, :ambiguous_pending_continuation}

  defp retire_delivered_worker(state, continuation) do
    command_id = Map.get(continuation, :command_id)

    {retired, retained} =
      Enum.split_with(state.workers, fn {_ref, worker} ->
        not is_nil(command_id) and Map.get(worker, :command_id) == command_id
      end)

    Enum.each(retired, fn {_ref, worker} ->
      cancel_timer(worker.timer)
      if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
      if worker.pid && not governed?(worker.kind), do: Process.exit(worker.pid, :kill)
    end)

    %{state | workers: Map.new(retained)}
  end

  defp outbox_continuation(state, id) do
    case Map.fetch(state.outbox, id) do
      {:ok, entry} ->
        {tag, extra} = recovery_continuation(state, entry)
        worker = %{kind: entry.command.kind, tag: tag, event: entry.event, command_id: id}
        {:ok, Map.merge(worker, Map.new(extra))}

      :error ->
        {:error, :unknown_command_continuation}
    end
  end

  defp governed?(kind),
    do: kind in [:propose, :confirm_pending, :explain_pending, :resume_pending]

  defp resolving_pending?(state) do
    case Map.get(state.pending, state.foreground) do
      %{status: :resolving} -> true
      _ -> false
    end
  end

  defp uncertain_governed(
         %{activity: %{revision: revision}} = state,
         _ref,
         %{activity_revision: old} = worker,
         _reason
       )
       when old != revision do
    ActivityBinding.report(
      state,
      {:effect, {:governed_unknown, %{command_id: worker.command_id}}}
    )

    state
  end

  defp uncertain_governed(state, ref, worker, reason) do
    notify(state, {:recovery_required, Map.get(worker, :command_id), worker.kind})

    if Map.get(worker, :uncertain, false) do
      state
    else
      workers =
        if Map.has_key?(state.workers, ref),
          do: Map.put(state.workers, ref, Map.put(worker, :uncertain, true)),
          else: state.workers

      state =
        %{state | workers: workers} |> suspend_uncertain_pending(worker) |> Checkpoint.save()

      conversation(
        state,
        :handle_result,
        [
          worker.tag,
          {:governed_unknown,
           %{command_id: Map.get(worker, :command_id), reason: inspect(reason, limit: 10)}}
        ],
        worker.event
      )
    end
  end

  defp suspend_uncertain_pending(state, worker) do
    case Map.get(state.pending, Map.get(worker, :pending_id)) do
      %{kind: :consent} = pending ->
        pending = %{pending | status: :uncertain}

        %{
          state
          | pending: Map.put(state.pending, pending.id, pending),
            foreground: if(state.foreground == pending.id, do: nil, else: state.foreground)
        }

      _ ->
        state
    end
  end

  defp event_id(nil), do: nil
  defp event_id(event), do: event.id
  defp make_pending_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  @doc false
  @spec notify_consumer(pid() | nil, pid(), term(), binary() | nil) :: term()
  def notify_consumer(consumer, runtime, event, session) when is_pid(consumer) do
    if session,
      do: send(consumer, {__MODULE__, session, :activity_mount_event, runtime, event}),
      else: send(consumer, {Spectre.Server, runtime, event})
  end

  def notify_consumer(_, _, _, _), do: :ok

  @doc false
  @spec notify_service(map(), term()) :: term()
  def notify_service(%{activity_output: sink}, event) when not is_nil(sink),
    do: Activities.output(sink, event)

  def notify_service(%{activity: activity}, _event) when not is_nil(activity), do: :ok

  def notify_service(context, event),
    do:
      notify_consumer(
        context.consumer,
        context[:runtime],
        event,
        if(context[:activity_mount], do: context[:session])
      )

  defp mount_output(state, identity, event) do
    notify(state, {:activity, identity, {:output, event}})

    if ActivityMounts.preview?(event) or match?({:diagnostics_changed, _}, event),
      do: state,
      else: conversation(state, :handle_activity, [identity, {:output, event}], nil) |> finish()
  end

  defp notify(%{opts: opts, activity: %{}, consumer: pid} = state, event) when is_pid(pid) do
    if opts[:activity_mount] do
      identity = Map.put(ActivityBinding.public(state), :type, {:mount, opts[:activity_mount].id})
      notify_consumer(pid, self(), {:activity_output, identity, event}, state.submission_epoch)
    else
      notify_activity(state, event)
    end
  end

  defp notify(%{consumer: pid} = state, event) when is_pid(pid),
    do:
      notify_consumer(
        pid,
        self(),
        event,
        if(Keyword.has_key?(state.opts, :activity_mount), do: state.submission_epoch)
      )

  defp notify(_, _), do: :ok

  defp notify_activity(state, event) do
    if sink = ActivityBinding.output_sink(state), do: Activities.output(sink, event)
  end

  # The consumer does not ACK the public API. Shed lossy Activity output when
  # a local consumer is behind, independently of Root lifecycle delivery.
  defp activity_output_consumer_ready?(pid) when is_pid(pid) and node(pid) == node() do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, count} -> count < 256
      nil -> false
    end
  end

  defp activity_output_consumer_ready?(pid), do: is_pid(pid)
end
