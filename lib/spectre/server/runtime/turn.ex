defmodule Spectre.Server.Runtime.Turn do
  @moduledoc false

  # Tracks the active turn and flushes memory before the next queued input.
  alias Spectre.Server.{Checkpoint, Runtime}
  alias Spectre.Server.Runtime.{ActivityControl, Notifications, Waits, Workers}

  def finish(%{current: nil} = state) do
    state = flush_memory(state)

    if not :queue.is_empty(state.queue) and not Waits.resolving_pending?(state),
      do: send(self(), {Runtime, state.control, :pump})

    ActivityControl.check_idle(state)
  end

  def finish(state) do
    id = state.current.id

    busy =
      Enum.any?(state.workers, fn {_ref, worker} ->
        worker.kind != :await_reply and not Map.get(worker, :detached, false) and
          event_id(worker.event) == id
      end)

    if busy do
      state
    else
      Spectre.Server.Metrics.emit(
        state,
        [:turn, :stop],
        %{
          duration_us: Spectre.Server.Metrics.elapsed(state[:turn_started_at]),
          queued: :queue.len(state.queue)
        },
        %{}
      )

      if state.opts[:notify_turn_completion], do: Notifications.emit(state, {:turn_finished, id})
      send(self(), {Runtime, state.control, :pump})

      state
      |> flush_memory()
      |> Map.put(:current, nil)
      |> Checkpoint.save()
      |> ActivityControl.check_idle()
    end
  end

  defp flush_memory(state) do
    entries = state.memory_dirty
    state = %{state | memory_dirty: %{}}

    Enum.reduce(entries, state, fn {id, entry}, state ->
      Workers.start(
        %{state | active_command: nil},
        :remember,
        nil,
        entry.event,
        [],
        fn state ->
          Spectre.Server.Memory.remember(
            state.agent,
            entry.event.input,
            entry.text,
            Workers.service_context(state, entry.event),
            memory_event_id: id
          )
        end,
        detached: true
      )
    end)
  end

  def update_current(%{current: %{id: id}} = state, %{id: id} = event),
    do: %{state | current: event}

  def update_current(state, _event), do: state

  def event_id(nil), do: nil
  def event_id(event), do: event.id
end
