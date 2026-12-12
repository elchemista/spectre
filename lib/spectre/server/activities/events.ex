defmodule Spectre.Server.Activities.Events do
  @moduledoc false

  alias Spectre.Server.Activities
  alias Spectre.Server.Activities.{Entries, Session}

  @event_limit 256

  @spec emit(map(), String.t(), map(), term()) :: map()
  def emit(%{managed: nil, root: nil} = state, _ref, _entry, _event), do: state

  def emit(state, ref, entry, event) do
    enqueue(state, Spectre.Identity.uuid7(), Entries.public(ref, entry), event)
  end

  @spec enqueue(map(), String.t(), map(), term(), [tuple()]) :: map()
  def enqueue(state, id, identity, event, records \\ []) do
    message = {id, Map.put(identity, :event_id, id), event}

    if reliable?(event) do
      order = System.unique_integer([:monotonic])
      Session.record(state, [{{:event, id}, {order, message}} | records])
    end

    events = queue_event(state.events, message)
    deliver_next(%{state | events: events})
  end

  @spec acknowledge(map(), String.t()) :: map()
  def acknowledge(state, id) do
    {^id, _, event} = state.delivery
    if reliable?(event), do: Session.erase(state, {:event, id})
    deliver_next(%{state | delivery: nil})
  end

  # Ordinary output may be dropped under load. A terminal result or governed
  # outcome stays queued until its recipient acknowledges the delivery.
  defp queue_event(queue, message) do
    queue = :queue.in(message, queue)

    if :queue.len(queue) > @event_limit do
      :queue.delete_with(fn {_, _, event} -> not reliable?(event) end, queue)
    else
      queue
    end
  end

  defp reliable?({status, _}) when status in [:failed, :completed, :effect], do: true
  defp reliable?(:cancelled), do: true
  defp reliable?(_), do: false

  @spec resume(map()) :: map()
  def resume(state) do
    deliver_next(%{state | delivery_paused: false})
  end

  # Keep queued events at the coordinator. Slow callbacks and checkpoint writes
  # must not cause the Root's mailbox to grow with every lifecycle or output.
  defp deliver_next(%{root: root, delivery_paused: false, delivery: nil} = state)
       when is_pid(root) do
    case :queue.out(state.events) do
      {{:value, {id, identity, event} = message}, events} ->
        send(root, {Activities, state.root_control, :lifecycle, self(), id, identity, event})
        %{state | delivery: message, events: events}

      {:empty, _} ->
        state
    end
  end

  defp deliver_next(state), do: state

  @spec to_parent(map(), String.t(), map(), term()) :: map()
  def to_parent(state, ref, %{parent: parent} = child, event) do
    case state.entries[parent] do
      %{pid: pid, status: :running} = entry when is_pid(pid) ->
        id = Spectre.Identity.uuid7()
        message = {id, Map.put(Entries.public(ref, child), :event_id, id), event}
        Entries.put(state, parent, queue_child_event(entry, state, message))

      _ ->
        state
    end
  end

  # Allow one unacknowledged event per parent. Queued child events belong to
  # that parent execution and can be released when it stops.
  defp queue_child_event(%{child_delivery: _} = entry, _state, message) do
    events = queue_event(Map.get(entry, :child_events, :queue.new()), message)
    Map.put(entry, :child_events, events)
  end

  defp queue_child_event(entry, state, message), do: deliver_child_event(entry, state, message)

  defp deliver_child_event(entry, state, {id, identity, event}) do
    send(entry.pid, {Activities, state.activity_control, :child_lifecycle, identity, event})
    Map.put(entry, :child_delivery, id)
  end

  @spec acknowledge_child(map(), String.t(), map()) :: map()
  def acknowledge_child(state, ref, entry) do
    case :queue.out(Map.get(entry, :child_events, :queue.new())) do
      {{:value, message}, events} ->
        entry = entry |> Map.put(:child_events, events) |> deliver_child_event(state, message)
        Entries.put(state, ref, entry)

      {:empty, _} ->
        Entries.put(state, ref, Map.drop(entry, [:child_delivery, :child_events]))
    end
  end
end
