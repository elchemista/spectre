defmodule Spectre.Server.Inbox do
  @moduledoc false

  def mark_seen(state, id) do
    order =
      if Map.has_key?(state.seen_events, id),
        do: List.delete(state.seen_event_order, id),
        else: state.seen_event_order

    order = order ++ [id]
    limit = max(1, Keyword.get(state.opts, :max_seen_events, 4_096))
    {expired, retained} = Enum.split(order, max(0, length(order) - limit))
    seen = state.seen_events |> Map.put(id, true) |> Map.drop(expired)
    %{state | seen_events: seen, seen_event_order: retained}
  end

  def acquire_result(%{processing_result: nil} = state), do: state

  def acquire_result(state) do
    id = state.processing_result
    entry = Map.get(state.inbox, id)
    external_id = get_in(state.inbox, [id, :worker, :external_event_id])

    state = %{state | inbox: Map.delete(state.inbox, id), processing_result: nil}
    state = mark_seen(state, id)
    state = if external_id, do: mark_seen(state, external_id), else: state
    release_lifecycle_following(state, entry)
  end

  def release_lifecycle_following(state, %{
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

  def release_lifecycle_following(state, _entry), do: state
end
