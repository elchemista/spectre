defmodule Spectre.Server.RuntimeTransitionTest do
  use ExUnit.Case, async: true

  alias Spectre.Server.{Command, Inbox}
  alias Spectre.Server.GAM.Managed.CommandStatus
  alias Spectre.Server.Runtime.{Outbox, Pending, Turn, Waits}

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

  test "acquiring a lifecycle receipt releases its eligible commands once and in order" do
    for {status, released} <- [applied: [:first, :independent], rejected: [:independent]] do
      worker = %{
        kind: :lifecycle_completion,
        external_event_id: :external,
        following: [:first, :missing, :independent]
      }

      receipt = %{worker: worker, result: {:pending_lifecycle, %{status: status}}}

      state = %{
        opts: [max_seen_events: 2],
        seen_events: %{old: true},
        seen_event_order: [:old],
        processing_result: :receipt,
        inbox: %{receipt: receipt, other: :waiting},
        outbox: %{
          first: %{blocked_by: :receipt},
          independent: %{blocked_by: :receipt, lifecycle_independent: true},
          unrelated: %{blocked_by: :other}
        },
        released_commands: []
      }

      acquired = Inbox.acquire_result(state)
      assert acquired.processing_result == nil
      assert acquired.inbox == %{other: :waiting}
      assert acquired.seen_events == %{receipt: true, external: true}
      assert acquired.seen_event_order == [:receipt, :external]
      assert Keyword.keys(acquired.released_commands) == released
      assert acquired.outbox.unrelated == %{blocked_by: :other}
      assert Map.delete(acquired.outbox, :unrelated) == Map.new(acquired.released_commands)

      refute Enum.any?(acquired.released_commands, fn {_, cmd} ->
               Map.has_key?(cmd, :blocked_by)
             end)

      assert Inbox.acquire_result(acquired) == acquired
    end
  end

  test "a late event cannot replace or reopen a turn" do
    state = %{current: %{id: "current"}}
    event = %{id: "current", memory: ["updated"]}
    assert Turn.update_current(state, event).current == event
    assert Turn.update_current(state, %{id: "previous"}) == state
    assert Turn.update_current(%{current: nil}, event) == %{current: nil}
  end

  test "suspending or deleting an older wait preserves the new foreground" do
    state = state(:reply, :foreground)
    suspended = Waits.suspend(state, :wait)
    assert suspended.foreground == nil
    assert suspended.pending.wait.status == :suspended

    next = %{id: :next, status: :foreground}

    resumed =
      suspended
      |> put_in([:pending, :next], next)
      |> Map.merge(%{foreground: :next, pending_timers: %{}, close_timers: %{}})

    assert Waits.suspend(resumed, :wait) == resumed

    assert %{foreground: :next, pending: %{next: ^next} = remaining} =
             Waits.delete(resumed, :wait)

    refute Map.has_key?(remaining, :wait)
    assert Waits.delete(resumed, :next).foreground == nil
  end
end
