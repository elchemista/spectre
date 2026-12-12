defmodule Spectre.Server.RuntimeTransitionTest do
  use ExUnit.Case, async: true

  alias Spectre.Server.Command
  alias Spectre.Server.GAM.Managed.CommandStatus
  alias Spectre.Server.Runtime.{Outbox, Pending}

  defp state(kind, status) do
    item = %{
      id: :wait,
      kind: kind,
      revision: 3,
      status: status,
      command_id: "original",
      on_result: :done,
      origin: %{id: "before"},
      shown_at_sequence: 4
    }

    %{
      pending: %{wait: item},
      foreground: :wait,
      outbox: %{},
      operations: %{},
      workers: %{},
      activity: nil
    }
  end

  test "only a new input targeting the current presentation can resolve it" do
    state = state(:consent, :foreground)
    command = %Command{kind: :confirm_pending, args: [:wait]}
    event = %{id: "next", sequence: 5, pending_snapshot: %{id: :wait, revision: 3}}

    assert :ok = Pending.validate_stateful_commands!(state, [command], event)

    for stale <- [
          %{event | sequence: 4},
          %{event | id: "before"},
          %{event | pending_snapshot: %{id: :wait, revision: 2}},
          Map.put(event, :delegated, true)
        ] do
      assert_raise ArgumentError, ~r/presentation revision/, fn ->
        Pending.validate_stateful_commands!(state, [command], stale)
      end

      assert {:stale_consent, :done} =
               Pending.prepare_current_conversation(state, %{commands: [command]}, stale)
    end

    assert_raise ArgumentError, ~r/foreground input/, fn ->
      Pending.validate_stateful_commands!(state, [command], nil)
    end

    for status <- [:resolving, :uncertain] do
      busy = state(:consent, status)
      assert CommandStatus.pending(busy, "original") == status

      assert_raise ArgumentError, ~r/under reconciliation/, fn ->
        Pending.validate_stateful_commands!(busy, [command], event)
      end
    end
  end

  test "a reply wait cannot take over an occupied foreground or reroute missing input" do
    state = %{state(:reply, :suspended) | foreground: :other}

    for cmd <- [
          %Command{kind: :resume_pending, args: [:wait]},
          %Command{kind: :await_reply, args: [:new], opts: [foreground: true]}
        ] do
      assert_raise ArgumentError, ~r/foreground wait/, fn ->
        Pending.validate_stateful_commands!(state, [cmd], nil)
      end
    end

    assert_raise ArgumentError, ~r/input interaction/, fn ->
      Pending.validate_stateful_commands!(
        state,
        [%Command{kind: :route_current_input, args: []}],
        nil
      )
    end
  end

  test "recovery routes one pending continuation and refuses ambiguous ownership" do
    state = state(:consent, :resolving)

    assert {:ok, %{tag: :done, event: %{id: "before"}, pending_id: :wait}} =
             Outbox.delivery_worker(state, {:pending, :wait})

    assert {:error, :unknown_command_continuation} =
             Outbox.delivery_worker(state, {:command, "missing"})

    command = %Command{kind: :confirm_pending, args: [:wait]}
    worker = %{pending_id: :wait, command_id: "decision"}
    state = %{state | workers: %{self() => worker}, outbox: %{"decision" => %{command: command}}}
    assert {:ok, ^worker} = Outbox.delivery_worker(state, {:pending, :wait})

    conflicting = put_in(state.outbox["another"], %{command: command})

    assert {:error, :ambiguous_pending_continuation} =
             Outbox.delivery_worker(conflicting, {:pending, :wait})
  end
end
