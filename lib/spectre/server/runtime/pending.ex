defmodule Spectre.Server.Runtime.Pending do
  @moduledoc false
  alias Spectre.Flow.Port, as: FlowPort
  alias Spectre.Server.{Command, InputWait, PendingLifecycle}

  def validate_input_options([]), do: :ok

  def validate_input_options(pending: {id, revision})
      when not is_nil(id) and is_integer(revision) and revision > 0, do: :ok

  def validate_input_options(_opts), do: {:error, :unsupported_input_options}

  @spec validate_pending_target(map(), nil | {term(), pos_integer()}) :: :ok | {:error, atom()}
  def validate_pending_target(_state, nil), do: :ok

  def validate_pending_target(state, {id, revision}) do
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

  defp foreground_wait?(state, opts, event),
    do:
      Keyword.get(opts, :foreground, false) and
        (not targeted_input_wait?(state, opts, event) or not is_nil(opts[:accept]))

  def targeted_input_wait?(state, opts, event),
    do:
      not is_nil(state.activity) or not is_nil(FlowPort.owner(flow_route(event))) or
        not is_nil(opts[:accept]) or not is_nil(opts[:prompt])

  def inherit_flow_route(event, %{routing: routing} = origin) do
    if FlowPort.owner(flow_route(origin)), do: %{event | routing: routing}, else: event
  end

  def inherit_flow_route(event, _origin), do: event

  def flow_route(%{routing: %{route: %Spectre.Route{} = route}}), do: route
  def flow_route(_event), do: nil

  def prepare_current_conversation(state, returned, event) do
    case stale_confirmation(state, returned.commands, event) do
      nil -> validate_conversation_commands(state, returned, event)
      pending -> {:stale_consent, pending.on_result}
    end
  end

  def expired_schedule(state, commands) do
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

  def validate_stateful_commands!(state, commands, event) do
    if Enum.any?(commands, &(&1.kind in [:complete_activity, :fail_activity])) and
         (is_nil(state.activity) or length(commands) != 1),
       do: raise(ArgumentError, "an Activity terminal command must end its own callback")

    if length(commands) > 1 and Enum.any?(commands, &(&1.kind == :navigate)),
      do: raise(ArgumentError, "navigate must be the only command in its callback")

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
    different? = event.id != (pending.origin && pending.origin.id)

    snapshot_valid? and newer? and different? and not Map.get(event, :delegated, false)
  end
end
