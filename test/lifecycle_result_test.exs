defmodule Spectre.LifecycleResultTest do
  use ExUnit.Case, async: true
  alias Spectre.{Awaitable, Effect, Lifecycle, Result, State}

  test "an unmatched answer increments the same policy wait and expiry cancels only its effect" do
    effect = %Effect{id: "refund", kind: :action, run_id: "order"}
    {:ok, opened} = Lifecycle.stage(%State{}, effect, %{policy: :consent, resolver: :external})
    id = opened.awaitable.id

    assert {:error, {:approval_pending, ^id}} =
             Lifecycle.stage(opened.to, %{effect | run_id: "other"}, :review)

    assert {:ok, attempted} = Lifecycle.apply(opened.to, {:policy_attempt, id})
    assert attempted.awaitable.attempts == 1
    assert attempted.metadata.attempts == 1
    assert {:ok, expired} = Lifecycle.apply(attempted.to, {:expire_policy, id})
    assert expired.effect.id == effect.id
    assert expired.effect.status == :cancelled
    assert expired.awaitable.status == :expired
    assert expired.to.pending_effects == []
    assert {:error, _} = Lifecycle.apply(expired.to, {:expire_policy, id})

    for kind <- [:accept, :reject] do
      mismatched = %{opened.to | awaitables: [%{opened.awaitable | run_id: "other"}]}

      assert {:error, {:policy_lifecycle_run_mismatch, ^id, "other"}} =
               Lifecycle.resolve_policy(mismatched, id, kind, :answer)
    end

    assert {:error, {:invalid_policy_resolution, ^id, :unknown, :answer}} =
             Lifecycle.resolve_policy(opened.to, id, :unknown, :answer)
  end

  test "host results select effects and awaitables by run, authority, and terminal status" do
    waiting = %Effect{id: "refund", kind: :action, status: :waiting_policy, run_id: "order"}
    active = %{waiting | id: "second", run_id: "other", status: :approved}
    external = Awaitable.open_policy(:consent, waiting, resolver: :external)
    result = %Result{effects: [waiting, active], awaitables: [external]}
    assert Result.pending_effect(result) == waiting
    assert Result.pending_effect(result, "other") == active
    assert Result.executable_effect(result) == nil
    assert Result.executable_effect(%{result | metadata: %{lifecycle_run_id: "other"}}) == active
    assert Result.open_awaitable(result) == external
    assert Result.boundary_awaitable(result) == nil
    assert Result.boundary_awaitable(%{result | events: [%{type: :awaitable_opened}]}) == external
    local = %{external | resolver: :conversation}
    assert Result.boundary_awaitable(%{result | awaitables: [local]}) == local
    assert Result.open_awaitable(%{result | state: %State{}}) == nil
    assert Result.pending_effect(%{result | state: %State{}}) == nil
    done = %{waiting | status: :completed, result: "done"}
    closed = Awaitable.cancel(external)
    completed = %{result | effects: [done, active], awaitables: [closed]}
    assert Result.completions(completed) == [done, closed]
    assert Result.latest_completion(completed) == done
    assert Result.latest_completion(%{completed | effects: []}) == closed
  end

  test "replaying a failed effect preserves its recorded outcome while cancellation respects run ownership" do
    staged = %Effect{id: "delivery", kind: :action, run_id: "first"}
    {:ok, first} = Lifecycle.stage(%State{}, staged)
    {:ok, both} = Lifecycle.stage(first.to, %{staged | run_id: "second", id: "email"})
    {:ok, cancelled} = Lifecycle.apply(both.to, {:cancel_pending, :operator, "second"})
    assert [^staged] = cancelled.to.pending_effects
    {:ok, failed} = Lifecycle.apply(cancelled.to, {:fail_effect, staged.id, :unavailable})
    {:ok, replay} = Lifecycle.apply(failed.to, {:replay_effect, staged.id})
    assert replay.replayed?
    assert replay.effect == failed.effect
    assert replay.to == failed.to
    {:ok, closed} = Lifecycle.apply(both.to, {:cancel_pending, :shutdown})
    assert closed.metadata.count == 2
    assert closed.to.pending_effects == []
    {:ok, gated} = Lifecycle.stage(%State{}, staged, :consent)

    assert {:error, {:invalid_effect_transition, "delivery", :waiting_policy, :failed}} =
             Lifecycle.apply(gated.to, {:fail_effect, staged.id, :premature})
  end
end
