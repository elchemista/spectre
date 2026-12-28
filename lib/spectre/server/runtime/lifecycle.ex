defmodule Spectre.Server.Runtime.Lifecycle do
  @moduledoc false

  # Commits pending lifecycle transitions and releases dependent commands
  # only after the receipt has been acquired.
  alias Spectre.Server.{Checkpoint, Command, Inbox, PendingLifecycle}
  alias Spectre.Server.Runtime.{Callbacks, Notifications, Transitions, Turn, Waits, Workers}

  def block_following(state, id, entry, remaining) do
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

  def entry?(state, entry),
    do:
      not Map.get(entry, :lifecycle_authorized, false) and
        PendingLifecycle.command?(state, entry.command)

  def execute_entry(state, id, %{lifecycle: lifecycle} = entry) do
    context = Workers.service_context(state, entry.event)

    Workers.start(
      %{state | active_command: id},
      :pending_lifecycle,
      id,
      entry.event,
      [],
      fn state ->
        Workers.bridge(state, :record_lifecycle, [
          lifecycle.event,
          context,
          []
        ])
      end,
      lifecycle_event_id: lifecycle.event.id
    )
    |> Map.put(:active_command, nil)
  end

  def execute_entry(state, id, entry) do
    case PendingLifecycle.prepare(state, id, entry) do
      {:ok, lifecycle} ->
        entry = Map.put(entry, :lifecycle, lifecycle)
        state = %{state | outbox: Map.put(state.outbox, id, entry)} |> Checkpoint.save()
        execute_entry(state, id, entry)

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

  def result(state, worker, result) do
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
    state = Waits.reconcile_close_timers(state)
    execute_entry(state, id, entry)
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
      Transitions.worker_result(
        %{state | processing_result: id},
        completion,
        {:pending_lifecycle, result}
      )

    state |> Inbox.acquire_result() |> Checkpoint.save() |> Waits.reconcile_close_timers()
  end

  def callback(state, %{expiry_result: tag, event: %{entry_request: _}} = entry, %{
        status: :applied
      }) do
    reason = if entry[:policy_closed], do: :closed_by_policy, else: :expired

    Spectre.Server.Runtime.Entry.complete(
      state,
      Map.put(entry, :tag, tag),
      nil,
      {:consent, reason}
    )
  end

  def callback(state, %{expiry_result: tag, policy_closed: true} = entry, %{
        status: :applied
      }),
      do:
        Callbacks.conversation(
          state,
          :handle_result,
          [tag, {:consent, :closed_by_policy}],
          entry.event
        )

  def callback(state, %{expiry_result: tag} = entry, %{status: :applied}),
    do: Callbacks.conversation(state, :handle_result, [tag, {:consent, :expired}], entry.event)

  def callback(state, entry, result) do
    tag = Keyword.get(entry.command.opts, :on_result, :pending_lifecycle)

    Callbacks.conversation(
      state,
      :handle_result,
      [tag, {:pending_lifecycle, result}],
      entry.event
    )
  end

  defp cleanup_lifecycle_transition(state, %{
         event: %{kind: :close, status: :applied, pending_id: id}
       }) do
    {closed, keep} =
      Enum.split_with(state.workers, fn {_ref, worker} ->
        worker.kind == :await_reply and Map.get(worker, :pending_id) == id
      end)

    Enum.each(closed, fn {_ref, worker} -> Workers.cancel_timer(worker.timer) end)

    outbox =
      Enum.reduce(closed, state.outbox, fn {_ref, worker}, acc ->
        Map.delete(acc, worker.command_id)
      end)

    %{state | workers: Map.new(keep), outbox: outbox}
    |> Waits.cancel_pending_timer(id)
    |> Waits.cancel_close_timer(id)
  end

  defp cleanup_lifecycle_transition(state, _lifecycle), do: state

  defp lifecycle_error(state, entry, reason) do
    Notifications.emit(state, {:pending_lifecycle_error, Turn.event_id(entry.event), reason})
    tag = Keyword.get(entry.command.opts, :on_result, :pending_lifecycle)

    Callbacks.conversation(
      state,
      :handle_result,
      [tag, {:error, {:pending_lifecycle, reason}}],
      entry.event
    )
  end

  def timed_close(state, timer, id \\ Spectre.Identity.uuid7()) do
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
        execute_entry(state, id, entry)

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
end
