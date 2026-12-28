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

  alias Spectre.Server.{
    Activities,
    ActivityBinding,
    ActivityMounts,
    Checkpoint,
    Contracts,
    Delivery,
    Failure,
    Inbox,
    InferenceBudget,
    InputWait,
    Metrics,
    Ref,
    Reset,
    Session,
    Submission,
    Tool
  }

  alias Spectre.Server.GAM.Managed

  alias Spectre.Server.Runtime.{
    Acquisition,
    ActivityControl,
    Bootstrap,
    Callbacks,
    Commands,
    Consent,
    Diagnostics,
    Input,
    Lifecycle,
    Notifications,
    Outbox,
    Pending,
    Recovery,
    Results,
    Storage,
    Submissions,
    Turn,
    Workers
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
      |> Bootstrap.initial_state()
      |> Checkpoint.load()
      |> Tool.validate_persisted!()

    cond do
      state.activity && state.opts[:activity_mount] ->
        send(self(), {__MODULE__, state.control, :recover})
        Bootstrap.register_activity_mount(state)
        Bootstrap.init_application(state)

      state.activity ->
        {:ok, state}

      true ->
        Bootstrap.init_root(state)
    end
  catch
    {:managed_gam_start_failed, reason} -> {:stop, reason}
  end

  @impl true
  def handle_call({__MODULE__, :activities, opts}, {caller, _}, state) do
    reply = ActivityControl.query(state, caller, opts, &{:ok, Activities.list(&1)}, {:ok, []})
    {:reply, reply, state}
  end

  def handle_call({__MODULE__, :activity, target, opts}, {caller, _}, state) do
    reply =
      ActivityControl.query(
        state,
        caller,
        opts,
        &Activities.view(&1, target),
        {:error, :unknown_activity}
      )

    {:reply, reply, state}
  end

  def handle_call({__MODULE__, :signal_activity, target, signal, opts}, {caller, _}, state),
    do: ActivityControl.request(state, caller, target, {:signal, signal}, opts)

  def handle_call({__MODULE__, :cancel_activity, target, opts}, {caller, _}, state),
    do: ActivityControl.request(state, caller, target, :cancel, opts)

  def handle_call({__MODULE__, :freeze_reset, control}, _from, state) do
    with {_parent, ^control} <- state.opts[:activity_mount_parent],
         nil <- state.reset_request,
         :ok <- Reset.available(state, &Outbox.governed?/1) do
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
         :ok <- Reset.available(state, &Outbox.governed?/1),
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
    {:reply, Diagnostics.managed_call_safe(state, :view, [caller]), state}
  end

  def handle_call({__MODULE__, :gam_inspect, opts}, {caller, _}, state) do
    result =
      if caller == state.consumer and not Keyword.has_key?(state.opts, :activity_mount),
        do: Diagnostics.managed_call_safe(state, :diagnostics, [opts, caller]),
        else: {:error, :untrusted_audit_transport}

    {:reply, result, state}
  end

  def handle_call({__MODULE__, :diagnostics, mode, opts}, {caller, _}, state) do
    result =
      if caller == state.consumer,
        do: Diagnostics.read(state, mode, opts),
        else: {:error, :untrusted_audit_transport}

    {:reply, result, state}
  end

  def handle_call({__MODULE__, :diagnostics_subscribe}, {caller, _}, state) do
    if caller == state.consumer do
      result =
        if Keyword.has_key?(state.opts, :activity_mount),
          do: :ok,
          else: Diagnostics.managed_call_safe(state, :subscribe, [caller])

      if result == :ok do
        Enum.each(Map.values(state.activity_mount_current), &Diagnostics.subscribe(state, &1))
        {:reply, :ok, %{state | opts: Keyword.put(state.opts, :diagnostics_notifications, true)}}
      else
        {:reply, result, state}
      end
    else
      {:reply, {:error, :untrusted_audit_transport}, state}
    end
  end

  def handle_call({__MODULE__, :managed_read, kind, value}, {caller, _} = from, state)
      when kind in [:status, :balance] do
    if caller == state.consumer and not Keyword.has_key?(state.opts, :activity_mount) do
      request =
        case kind do
          :status -> {:status, value, Managed.CommandStatus.pending(state, value)}
          :balance -> {:balance, value}
        end

      case Workers.managed_call(state, :read, [request, from]) do
        :started -> {:noreply, state}
        error -> {:reply, error, state}
      end
    else
      {:reply, {:error, :untrusted_audit_transport}, state}
    end
  end

  def handle_call({__MODULE__, :reconcile, ref}, {caller, _} = from, state) do
    if caller == state.consumer and not Keyword.has_key?(state.opts, :activity_mount) do
      case Workers.managed_call(state, :reconcile, [ref, from]) do
        :started -> {:noreply, state}
        error -> {:reply, error, state}
      end
    else
      {:reply, {:error, :untrusted_governance_transport}, state}
    end
  end

  def handle_call({__MODULE__, :revoke}, {caller, _}, state) do
    if caller == state.consumer and not Keyword.has_key?(state.opts, :activity_mount),
      do: {:reply, Workers.managed_call(state, :revoke, []), state},
      else: {:reply, {:error, :untrusted_governance_transport}, state}
  end

  def handle_call({__MODULE__, :resolve_duty, ref, kind, opts}, {caller, _}, state) do
    if Keyword.has_key?(state.opts, :activity_mount),
      do: {:reply, {:error, :review_through_root_agent}, state},
      else: {:reply, Workers.managed_call(state, :dispose, [ref, kind, opts, caller]), state}
  end

  def handle_call({__MODULE__, :submit, operation, arguments, opts}, {caller, _}, state) do
    case Submission.acquire(state, caller, operation, arguments, opts) do
      {:ok, key, fingerprint} ->
        Submissions.commit(state, caller, operation, arguments, opts, key, fingerprint)

      {:existing, id} ->
        {:reply, {:ok, id}, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({__MODULE__, :submission_capacity}, {caller, _}, state) do
    if caller == state.consumer and not Keyword.has_key?(state.opts, :activity_mount),
      do: {:reply, {:ok, Submission.capacity(state)}, state},
      else: {:reply, {:error, :untrusted_governance_transport}, state}
  end

  def handle_call({__MODULE__, :presented, ref}, {caller, _}, state) do
    {:reply, Workers.managed_call(state, :presented, [ref, caller]), state}
  end

  def handle_call({__MODULE__, :approval_reply, id, decision}, from, state),
    do: Submissions.approval_io(state, {:reply, id, decision}, from)

  def handle_call({__MODULE__, :approval_query, operation}, from, state),
    do: Submissions.approval_io(state, operation, from)

  def handle_call({__MODULE__, :approval_message, %{"type" => type} = message}, from, state)
      when type in ["approval.request", "approval.cancelled"],
      do: Submissions.approval_io(state, {:message, message}, from)

  def handle_call({__MODULE__, :approval_message, message}, from, state) do
    case Workers.managed_call(state, :approval_message, [message]) do
      {:decision, activity_mount, ref, decision, proof} when activity_mount in [nil, :agent] ->
        if Consent.valid_decision_target?(Map.get(state.pending, state.foreground), ref),
          do: Consent.accept(state, ref, decision, proof),
          else: Consent.relay_decision(state, ref, decision, proof, from, :ok)

      {:decision, activity_mount, ref, decision, proof} ->
        case ActivityMounts.lookup(state.activity_mount_supervisor, activity_mount) do
          {:ok, child} ->
            Consent.relay_request(state, child, from, {:decision, ref, decision, proof})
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
      do: Consent.dispatch(state, activity_mount, ref, decision, from),
      else: {:reply, {:error, :untrusted_consent_transport}, state}
  end

  def handle_call({__MODULE__, :transport_input, activity_mount, value, opts}, from, state) do
    case ActivityMounts.lookup(state.activity_mount_supervisor, activity_mount) do
      {:ok, child} ->
        Consent.start_transport_query(state, child, from, value, opts)
        {:noreply, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({__MODULE__, :relay, token, {:decision, ref, decision, proof}}, _from, state) do
    case Keyword.get(state.opts, :activity_mount_parent) do
      {_parent, ^token} -> Consent.accept(state, ref, decision, proof)
      _ -> {:reply, {:error, :untrusted_consent_transport}, state}
    end
  end

  def handle_call({Activities, token, :decision, revision, ref, decision, proof}, _from, state) do
    case state.activity do
      %{token: ^token, revision: ^revision, ready: true, paused: false} ->
        Consent.accept(state, ref, decision, proof)

      _ ->
        {:reply, {:error, :superseded}, state}
    end
  end

  def handle_call({__MODULE__, :relay, token, {:input, value, opts, proof}}, _from, state) do
    case Keyword.get(state.opts, :activity_mount_parent) do
      {_parent, ^token} -> Input.accept_relay(state, value, opts, proof)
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
        Input.accept(state, Spectre.Input.new(input), dispatch, id, nil)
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
        ActivityControl.accept_input(state, caller, ref, target, value)

      _ ->
        {:reply, {:error, :unsupported_input_options}, state}
    end
  end

  def handle_call({__MODULE__, :input, value, opts}, {caller, _}, state) do
    input = Spectre.Input.new(value)

    with :ok <- Spectre.Input.validate(input),
         :ok <- Pending.validate_input_options(opts),
         :ok <- Pending.validate_pending_target(state, Keyword.get(opts, :pending)) do
      proof = Consent.textual_consent_proof(state, input, caller)
      Input.accept(state, input, nil, nil, Keyword.get(opts, :pending), proof)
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
        Results.accept_delivery(state, event_id, tag, result, from)
    end
  end

  def handle_call({__MODULE__, :identity}, {caller, _}, state) do
    ref =
      if subject = state.opts[:subject],
        do: Ref.new(state.agent, subject, state.opts)

    {:reply, %{agent: state.agent, ref: ref, consumer?: caller == state.consumer}, state}
  end

  def handle_call({InferenceBudget, token, op}, {pid, _}, state) do
    InferenceBudget.handle(state, token, pid, op)
  end

  def handle_call({__MODULE__, :status}, _from, state) do
    {:reply,
     %{
       assigns: state.assigns,
       navigation: if(state[:navigation], do: Map.take(state.navigation, [:active, :suspended])),
       inference_usage: if(map_size(state.inference_limits) > 0, do: state.inference_usage),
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
    state = Input.cancel_current(state)
    {:reply, :ok, Turn.finish(state)}
  end

  def handle_call(message, from, state),
    do: Callbacks.delegate_otp(:handle_call, [message, from], state)

  @impl true
  def handle_cast(
        {__MODULE__, :resume_reset, control},
        %{reset_request: %{kind: :activity_mount, control: control}} = state
      ),
      do: {:noreply, resume_reset_messages(state)}

  def handle_cast(message, %{reset_request: reset} = state) when is_map(reset),
    do: {:noreply, defer_reset(state, {:cast, message})}

  def handle_cast(message, state), do: Callbacks.delegate_otp(:handle_cast, [message], state)

  @impl true
  def handle_continue(value, %{reset_request: reset} = state) when is_map(reset),
    do: {:noreply, defer_reset(state, {:continue, value})}

  def handle_continue({__MODULE__, value}, state),
    do: Callbacks.delegate_otp(:handle_continue, [value], state)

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
    Notifications.emit(state, {:activities_unavailable, :coordinator_stopped})
    {:noreply, ActivityBinding.connect(state, :existing)}
  end

  def handle_info(
        {__MODULE__, control, :gam_storage_recovered, recovery},
        %{control: control} = state
      ) do
    {generation, recovery} = Map.pop(recovery, :activity_generation)
    state = Storage.rebind(state, recovery)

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

      {:noreply, Storage.rebind(state, recovery)}
    else
      {:noreply, state}
    end
  end

  def handle_info({__MODULE__, control, :approval_event, event}, %{control: control} = state) do
    case Failure.capture(fn -> Submissions.approval_event(state, event) end) do
      {:ok, :default} ->
        {:noreply, state}

      {:ok, {:private, private}} ->
        {:noreply, %{state | private: private}}

      {:ok, prepared} ->
        {:noreply, Callbacks.commit_acquisition(prepared) |> Turn.finish()}

      {:error, reason} ->
        Notifications.emit(state, {:approval_callback_error, reason})
        {:noreply, state}
    end
  end

  def handle_info(
        {__MODULE__, token, :decision_ready, {caller, _} = from, child, ref, decision,
         {:ok, pending}},
        %{control: token} = state
      ) do
    with true <- Consent.valid_decision_target?(pending, ref),
         {:ok, proof} <- Workers.managed_call(state, :authorize_decision, [ref, decision, caller]) do
      Consent.relay_request(state, child, from, {:decision, ref, decision, proof})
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

    proof = Consent.textual_consent_proof(proof_state, Spectre.Input.new(value), caller)
    Consent.relay_request(state, child, from, {:input, value, opts, proof})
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
        {:noreply, Lifecycle.timed_close(state, entry) |> Turn.finish()}
    end
  end

  def handle_info({__MODULE__, ref, :expire_pending, id}, state) do
    case Map.pop(state.pending_timers, ref) do
      {nil, _} ->
        {:noreply, state}

      {entry, timers} ->
        state = %{state | pending_timers: timers}
        {:noreply, Commands.expire_pending(state, id, entry.revision) |> Turn.finish()}
    end
  end

  def handle_info({__MODULE__, control, :recover}, %{control: control} = state) do
    {:noreply, Recovery.recover(state) |> Turn.finish()}
  end

  def handle_info({__MODULE__, control, :pump}, %{control: control} = state) do
    {:noreply, Input.pump(state)}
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
          if Notifications.output_consumer_ready?(state.consumer),
            do: Notifications.emit(state, {:activity, identity, event})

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
        Metrics.activity(state, event)
        Notifications.emit(state, {:activity, identity, event})

        state
        |> Inbox.mark_seen(id)
        |> Callbacks.conversation(:handle_activity, [identity, event], nil)
        |> Turn.finish()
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
      do:
        {:noreply,
         Callbacks.conversation(state, :handle_start, [activity.args], nil) |> Turn.finish()},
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
    state = ActivityControl.resume(state, revision)

    if function_exported?(state.server, :handle_signal, 2),
      do:
        {:noreply, Callbacks.conversation(state, :handle_signal, [signal], nil) |> Turn.finish()},
      else: {:noreply, state}
  end

  def handle_info(
        {Activities, token, :cancel, revision},
        %{activity: %{token: token, revision: current}} = state
      )
      when revision >= current do
    state = ActivityControl.resume(state, revision)
    {:stop, :normal, state}
  end

  def handle_info(
        {Activities, token, :child_lifecycle, _identity, _event} = message,
        %{activity: %{token: token, paused: true}} = state
      ),
      do: {:noreply, ActivityControl.defer(state, message)}

  def handle_info(
        {Activities, token, :child_lifecycle, %{event_id: id} = identity, event},
        %{activity: %{token: token, ready: true}} = state
      ) do
    state = Callbacks.conversation(state, :handle_activity, [identity, event], nil)
    ActivityBinding.report(state, {:child_ack, id})
    {:noreply, Turn.finish(state)}
  end

  def handle_info(
        {Activities, token, :reply_input, revision, target, input},
        %{activity: %{token: token, revision: revision, ready: true, paused: false}} = state
      ) do
    case InputWait.find(state.pending, target) do
      %{id: id} -> {:noreply, Commands.resolve_input_wait(state, id, input, nil) |> Turn.finish()}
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
    Workers.cancel_timer(worker.timer)
    state = put_in(state.workers[ref], %{worker | timer: nil, monitor: nil})

    {:noreply, ActivityControl.defer(state, message)}
  end

  def handle_info({__MODULE__, ref, :timeout} = message, %{activity: %{paused: true}} = state)
      when is_map_key(state.workers, ref), do: {:noreply, ActivityControl.defer(state, message)}

  def handle_info({__MODULE__, ref, :result, result}, state) do
    case Map.pop(state.workers, ref) do
      {nil, _} ->
        {:noreply, state}

      {worker, workers} ->
        if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
        Workers.cancel_timer(worker.timer)
        state = %{state | workers: workers}
        outcome = if match?({:error, _}, result), do: :error, else: :ok
        Metrics.stop_worker(state, worker, outcome)
        {:noreply, Results.receive_result(state, worker, result) |> Turn.finish()}
    end
  end

  def handle_info({__MODULE__, ref, :timeout}, state) do
    case Map.pop(state.workers, ref) do
      {nil, _} ->
        {:noreply, state}

      {worker, workers} ->
        state = %{state | workers: workers}
        Metrics.stop_worker(state, worker, :timeout)
        {:noreply, Results.timeout_worker(state, ref, worker) |> Turn.finish()}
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
    Notifications.emit(state, {:activity, identity, event})

    {:noreply,
     Callbacks.conversation(state, :handle_activity, [identity, event], nil) |> Turn.finish()}
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason} = message, state) do
    case Enum.find(state.workers, fn {_ref, worker} -> worker.monitor == monitor end) do
      nil ->
        Callbacks.delegate_otp(:handle_info, [message], state)

      {_ref, _worker} when is_map(state.activity) and state.activity.paused ->
        {:noreply, ActivityControl.defer(state, message)}

      {ref, worker} ->
        Workers.cancel_timer(worker.timer)
        state = %{state | workers: Map.delete(state.workers, ref)}
        Metrics.stop_worker(state, worker, :exit)

        state =
          if Outbox.governed?(worker.kind),
            do: Results.uncertain_governed(state, ref, worker, {:worker_exit, reason}),
            else:
              Results.receive_result(
                state,
                worker,
                Results.tool_failure(worker, {:worker_exit, reason})
              )

        {:noreply, Turn.finish(state)}
    end
  end

  def handle_info(
        {__MODULE__, token, :activity_mount_started, id, pid},
        %{control: token} = state
      ) do
    if Keyword.get(state.opts, :diagnostics_notifications, false),
      do: Diagnostics.subscribe(state, pid)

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
      Enum.each(Map.values(state.activity_mount_current), &Diagnostics.subscribe(state, &1))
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
           else: Callbacks.delegate_otp(:handle_info, [message], state)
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

  def handle_info(message, state), do: Callbacks.delegate_otp(:handle_info, [message], state)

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
      |> Bootstrap.new_state(state.server, state.boot_options)
      |> Map.put(:control, state.reset_request.control)
      |> Map.put(:managed_hosted, state.managed_hosted)
      |> Bootstrap.bind_managed(owner, session)
      |> then(&Map.put(&1, :tool_bindings, Tool.bindings!(&1)))

    result =
      Failure.capture(fn ->
        with {:ok, fresh} <- Bootstrap.start_activity_mounts(fresh),
             do: Bootstrap.init_application(fresh)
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
    Notifications.emit(
      fresh,
      {:reset,
       %{
         session: fresh.submission_epoch,
         previous_domain: previous.opts[:checkpoint_domain] |> elem(1),
         domain: elem(fresh.opts[:checkpoint_domain], 1)
       }}
    )

    GenServer.reply(previous.reset_request.from, :ok)
    {:noreply, Turn.finish(fresh), action}
  end

  @impl true
  def terminate(reason, state) do
    ActivityMounts.stop(state.activity_mount_supervisor)

    Enum.each(state.pending_timers, fn {_ref, entry} -> Workers.cancel_timer(entry.timer) end)
    Enum.each(state.close_timers, fn {_ref, entry} -> Workers.cancel_timer(entry.timer) end)

    Enum.each(state.workers, fn {_ref, worker} ->
      if worker.pid && not Outbox.governed?(worker.kind), do: Process.exit(worker.pid, :kill)
      Workers.cancel_timer(worker.timer)
    end)

    if close_managed?(state, reason),
      do: Managed.close(state.managed_owner)

    {ctx, _} = Callbacks.context(state, nil)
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
    {ctx, dispatch} = Callbacks.context(state, nil)

    upgraded =
      state
      |> Map.put(:tool_bindings, Tool.bindings!(state))
      |> Map.put(:entry_policies, Spectre.Agent.EntryPolicy.catalog(state.agent))
      |> Checkpoint.refresh_fingerprint()

    with :ok <- Checkpoint.validate_hot_upgrade(state, upgraded),
         {:ok, returned} <- state.server.code_change(old_vsn, ctx, extra) do
      Callbacks.validate_context!(returned, dispatch)
      if returned.commands != [], do: raise(ArgumentError, "code_change cannot start commands")
      Contracts.validate_assigns!(state.server, returned.assigns)
      Contracts.validate_retained!(state.server, state)
      upgraded = Tool.validate_persisted!(%{upgraded | assigns: returned.assigns})
      Acquisition.validate_tool_state!(upgraded)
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

  defp mount_output(state, identity, event) do
    Notifications.emit(state, {:activity, identity, {:output, event}})

    if ActivityMounts.preview?(event) or match?({:diagnostics_changed, _}, event),
      do: state,
      else:
        Callbacks.conversation(state, :handle_activity, [identity, {:output, event}], nil)
        |> Turn.finish()
  end

  @doc false
  defdelegate checkpoint_failed(state, reason), to: Storage

  @doc false
  @spec notify_consumer(pid() | nil, pid(), term(), binary() | nil) :: term()
  defdelegate notify_consumer(consumer, runtime, event, session), to: Notifications

  @doc false
  @spec notify_service(map(), term()) :: term()
  defdelegate notify_service(context, event), to: Notifications
end
