defmodule Spectre.Server.Runtime.Results do
  @moduledoc false

  # Matches deliveries to continuations and stages worker results in the inbox.
  # Unknown effect outcomes stay available for reconciliation.
  alias Spectre.Server.{ActivityBinding, Checkpoint, Delivery, Inbox, Operations, Tool}
  alias Spectre.Server.GAM.Managed

  alias Spectre.Server.Runtime.{
    ActivityControl,
    Callbacks,
    Lifecycle,
    Notifications,
    Outbox,
    Transitions,
    Turn,
    Workers
  }

  def timeout_worker(state, ref, worker) do
    if Outbox.governed?(worker.kind) do
      worker =
        worker |> Map.delete(:started_at) |> Map.put(:timer, nil) |> Map.put(:detached, true)

      state = %{state | workers: Map.put(state.workers, ref, worker)}
      uncertain_governed(state, ref, worker, :timeout)
    else
      if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
      if worker.pid, do: Process.exit(worker.pid, :kill)
      receive_result(state, worker, tool_failure(worker, :timeout))
    end
  end

  def accept_delivery(state, event_id, tag, result, from) do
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
      Workers.start(
        state,
        :resolve_delivery,
        nil,
        nil,
        [],
        fn state ->
          resolve_delivery_reference(state, tag, reference)
        end,
        reply_to: from,
        delivery_tag: tag,
        external_event_id: event_id
      )

    {:noreply, state}
  end

  defp dispatch_delivery(state, event_id, tag, result, _from) do
    case Outbox.delivery_worker(state, tag) do
      {:ok, worker} ->
        state = retire_delivered_worker(state, worker)
        {:reply, :ok, receive_result(state, worker, result, event_id) |> Turn.finish()}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp resolve_delivery_reference(state, _tag, reference),
    do:
      Workers.bridge(state, :resolve_result, [reference, Workers.service_context(state, nil), []])

  def receive_result(state, worker, result, result_id \\ nil)

  def receive_result(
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
        Callbacks.conversation(state, :handle_signal, [{:effect, result}], nil)

      {:governed, %{act: act}} when not is_nil(act) ->
        Callbacks.conversation(state, :handle_signal, [{:effect, result}], nil)

      {:pending, data} ->
        ActivityBinding.report(state, {:close_stale, ActivityControl.show_ref(data)})
        state

      _ ->
        state
    end
  end

  def receive_result(state, %{kind: :pending_lifecycle} = worker, result, _result_id),
    do: Lifecycle.result(state, worker, result)

  def receive_result(state, %{kind: :resolve_delivery} = worker, result, _result_id) do
    complete_delivery(state, worker, result)
  end

  # A detached memory flush has no durable command or inbox entry. The turn
  # was already checkpointed before its result could reach this callback.
  def receive_result(state, %{kind: :remember, command_id: nil} = worker, result, _result_id),
    do: Transitions.worker_result(state, worker, result)

  def receive_result(state, %{kind: :remember} = worker, result, _result_id) do
    state = %{state | outbox: Map.delete(state.outbox, Map.get(worker, :command_id))}
    state = Transitions.worker_result(state, worker, result)
    Checkpoint.save(state)
  end

  def receive_result(state, %{kind: :release_command} = worker, result, _result_id),
    do: Transitions.worker_result(state, worker, result)

  def receive_result(
        state,
        %{recovered: true, kind: kind} = worker,
        {:error, reason},
        _result_id
      )
      when kind in [:propose, :confirm_pending, :explain_pending, :resume_pending],
      do: uncertain_governed(state, nil, worker, {:reconciliation_unavailable, reason})

  def receive_result(
        state,
        %{uncertain: true, kind: kind} = worker,
        {:error, reason},
        _result_id
      )
      when kind in [:propose, :confirm_pending, :explain_pending, :resume_pending],
      do: uncertain_governed(state, nil, worker, {:reconciliation_unavailable, reason})

  def receive_result(state, worker, result, result_id) do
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
    Outbox.governed?(kind) and not Map.has_key?(state.outbox, id) and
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
        # A pass-through pre-route result only starts the replayable router.
        # Its acquisition and acknowledgement can share a single revision.
        staged =
          if safe_worker.kind == :pre_route and result == :cont,
            do: staged,
            else: Checkpoint.save(staged)

        staged =
          Transitions.worker_result(
            %{staged | processing_result: id},
            safe_worker,
            acquired_result
          )

        # Callback acquisition already saves its outbox together with the
        # consumed inbox entry before executing any commands.
        staged =
          if staged.processing_result,
            do: staged |> Inbox.acquire_result() |> Checkpoint.save(),
            else: staged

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

  def tool_failure(%{tool_identity: %{retry: :never} = identity} = worker, reason),
    do: Tool.unknown(identity, worker.command_id, reason)

  def tool_failure(%{kind: kind} = worker, reason) when kind in [:delegate, :delegate_route],
    do: {:activity_mount_unknown, %{command_id: Map.get(worker, :command_id), reason: reason}}

  def tool_failure(%{kind: :await_reply, input_wait: true}, :timeout), do: {:error, :expired}

  def tool_failure(%{kind: :start_activity}, :timeout),
    do: {:error, :activity_start_outcome_unknown}

  def tool_failure(%{kind: kind}, :timeout) when kind in [:signal_activity, :cancel_activity],
    do: {:error, :activity_control_outcome_unknown}

  def tool_failure(_worker, reason), do: {:error, reason}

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

    Workers.start(
      state,
      :resolve_delivery,
      nil,
      nil,
      [],
      fn state ->
        Workers.bridge(state, :resolve_command_result, [
          id,
          reference,
          Workers.service_context(state, nil),
          []
        ])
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

  def release_worker_journal(state, worker) do
    if Outbox.governed?(worker.kind),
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
      context = Workers.service_context(state, nil)

      Workers.start(
        %{state | active_command: nil},
        :release_command,
        nil,
        nil,
        [],
        fn state ->
          Workers.bridge(state, :release_command, [id, context, []])
        end,
        detached: true
      )
    else
      state
    end
  end

  defp deliver_resolved(state, worker, result) do
    with :ok <- Delivery.matching_pending(state, worker.delivery_tag, result),
         {:ok, continuation} <- Outbox.delivery_worker(state, worker.delivery_tag) do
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

  defp retire_delivered_worker(state, continuation) do
    command_id = Map.get(continuation, :command_id)

    {retired, retained} =
      Enum.split_with(state.workers, fn {_ref, worker} ->
        not is_nil(command_id) and Map.get(worker, :command_id) == command_id
      end)

    Enum.each(retired, fn {_ref, worker} ->
      Workers.cancel_timer(worker.timer)
      if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
      if worker.pid && not Outbox.governed?(worker.kind), do: Process.exit(worker.pid, :kill)
    end)

    %{state | workers: Map.new(retained)}
  end

  def uncertain_governed(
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

  def uncertain_governed(state, ref, worker, reason) do
    Notifications.emit(state, {:recovery_required, Map.get(worker, :command_id), worker.kind})

    if Map.get(worker, :uncertain, false) do
      state
    else
      workers =
        if Map.has_key?(state.workers, ref),
          do: Map.put(state.workers, ref, Map.put(worker, :uncertain, true)),
          else: state.workers

      state =
        %{state | workers: workers} |> suspend_uncertain_pending(worker) |> Checkpoint.save()

      Callbacks.conversation(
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
end
