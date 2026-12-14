defmodule Spectre.Server.Runtime.Recovery do
  @moduledoc false

  # Replays the inbox before the outbox, then restores timers and pending input.
  alias Spectre.Server.{Activities, ActivityBinding, Checkpoint, Inbox, Runtime, Tool}

  alias Spectre.Server.Runtime.{
    Commands,
    Consent,
    Input,
    Lifecycle,
    Reconciliation,
    Results,
    Submissions,
    Transitions,
    Turn,
    Waits,
    Workers
  }

  def recover(state) do
    state = restore_consent_events(state)
    state = Enum.reduce(state.inbox, state, &recover_inbox_entry/2)
    state = Enum.reduce(state.outbox, state, &recover_outbox_entry/2)
    state = Consent.apply_deferred_approval(state, Map.get(state.pending, state.foreground))

    state =
      Enum.reduce(state.pending, state, fn {_id, pending}, state ->
        Waits.arm_timer(state, pending)
      end)

    state |> Waits.reconcile_close_timers() |> recover_current()
  end

  defp restore_consent_events(%{gam_reattached: true} = state) do
    case Workers.managed_call(state, :consent_events, []) do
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
    state = Transitions.worker_result(%{state | processing_result: id}, worker, entry.result)
    state = state |> Inbox.acquire_result() |> Checkpoint.save()
    Results.release_worker_journal(state, entry.worker)
  end

  defp recover_outbox_entry({id, entry}, state) do
    cond do
      recovery_blocked?(state, id, entry) ->
        state

      Map.get(entry, :tool_contract_changed) == true ->
        Reconciliation.changed_tool(state, id, entry)

      Map.has_key?(entry, :lifecycle) ->
        Lifecycle.execute_entry(state, id, entry)

      entry.command.kind == :await_reply ->
        recover_reply_wait(state, id, entry)

      Map.has_key?(entry, :submission_key) and entry.execution_started == false ->
        {_reply, state} = Submissions.dispatch(state, id, entry, [])
        state

      replayable_entry?(state, entry) ->
        Commands.execute_entries(state, [{id, entry}])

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

        Results.receive_result(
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

        Results.receive_result(state, worker, Tool.unknown(identity, id, :interrupted))

      entry.command.kind in [:propose, :confirm_pending, :explain_pending, :resume_pending] ->
        Reconciliation.governed(state, id, entry)

      true ->
        Commands.execute_entry(state, id, entry)
    end
  end

  defp recover_activity_start(state, id, entry) do
    opts = entry.command.opts
    state = ActivityBinding.connect(state, :existing)

    case state.activity_connection do
      {coordinator, _generation} when is_pid(coordinator) ->
        Workers.start(
          %{state | active_command: id},
          :start_activity,
          opts[:on_result],
          entry.event,
          opts,
          fn _state -> Activities.recover_start(coordinator, id, opts[:as]) end
        )
        |> Map.put(:active_command, nil)

      _ ->
        command = %{
          kind: :start_activity,
          tag: opts[:on_result],
          event: entry.event,
          command_id: id
        }

        Results.receive_result(state, command, {:error, :activity_start_outcome_unknown})
    end
  end

  defp recovery_blocked?(state, id, entry),
    do: Map.has_key?(entry, :blocked_by) or active_command?(state, id)

  defp replayable_entry?(state, entry),
    do: Commands.local_reply_resume?(state, entry) or Map.get(entry, :execution_started) == false

  defp active_command?(state, id),
    do: Enum.any?(state.workers, fn {_ref, worker} -> Map.get(worker, :command_id) == id end)

  defp recover_reply_wait(state, id, entry) do
    [pending_id] = entry.command.args

    case Map.fetch(state.pending, pending_id) do
      {:ok, pending} -> restore_await(state, id, pending)
      :error -> Commands.execute_entry(state, id, entry)
    end
  end

  defp recover_current(%{current: nil} = state) do
    send(self(), {Runtime, state.control, :pump})
    state
  end

  defp recover_current(state) do
    id = state.current.id

    outstanding =
      Enum.any?(state.workers, fn {_ref, worker} -> Turn.event_id(worker.event) == id end)

    if outstanding, do: state, else: recover_idle_current(state, Map.get(state.current, :phase))
  end

  defp recover_idle_current(state, :commands), do: Turn.finish(state)

  defp recover_idle_current(state, _phase),
    do: Input.start_input_preparation(state, state.current)

  defp restore_await(state, command_id, pending) do
    ref = make_ref()

    timer =
      case pending.deadline do
        nil ->
          nil

        deadline ->
          Process.send_after(
            self(),
            {Runtime, ref, :timeout},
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
end
