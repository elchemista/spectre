defmodule Spectre.Server.Metrics do
  @moduledoc false

  def now, do: System.monotonic_time(:microsecond)
  def elapsed(nil), do: 0
  def elapsed(start), do: max(0, now() - start)

  def emit(state, event, measurements, metadata) do
    scope =
      if Map.get(state, :activity) || state.opts[:activity_mount], do: :activity, else: :root

    Spectre.Telemetry.emit(
      [:server | event],
      measurements,
      Map.put(metadata, :scope, scope),
      state.opts
    )
  end

  def queue(state, outcome) do
    emit(state, [:queue], %{depth: :queue.len(state.queue), limit: state.queue_limit}, %{
      outcome: outcome
    })
  end

  def stop_worker(state, %{started_at: start, kind: kind}, outcome) do
    emit(
      state,
      [:worker, :stop],
      %{duration_us: elapsed(start), active: map_size(state.workers)},
      %{kind: kind, outcome: outcome}
    )
  end

  def stop_worker(_, _, _), do: :ok

  def activity(state, event) do
    operation =
      case event do
        {status, _} when status in [:completed, :failed, :effect] -> status
        status when status in [:started, :cancelled, :paused, :resumed, :idle] -> status
        _ -> :other
      end

    emit(state, [:activity], %{count: 1}, %{event: operation})
  end
end
