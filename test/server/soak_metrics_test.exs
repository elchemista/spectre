Code.require_file("../../bench/support/soak_metrics.exs", __DIR__)

defmodule Spectre.Server.SoakMetricsTest do
  use ExUnit.Case, async: true
  alias Soak.Metrics

  test "a round accounts for the concurrent ping and generation without counting Activity input" do
    steps = [:ping, :ping, :root_stream, :activity_ask, :activity_stream, :ping, :activity_cancel]
    totals = Enum.reduce(steps, %{}, &Metrics.count(&2, &1))
    assert totals.root_turns == 5
    assert totals.ping == 4
    assert totals.ping_during_stream == 1
    assert totals.root_stream == 1
    assert totals.activity_stream == 1
    assert totals.activity_cancel == 1
  end

  test "a deadline on a sampling tick records the final round only once" do
    assert Metrics.next_action(29, 30, 60, 30) == :continue
    assert Metrics.next_action(30, 30, 60, 30) == {:sample, 60}
    assert Metrics.next_action(60, 60, 60, 30) == :finish
    assert Metrics.next_action(61, 60, 60, 30) == :finish
    assert Metrics.next_action(94, 30, 120, 30) == {:sample, 120}
  end

  test "any residual resource fails teardown even when all server sockets are closed" do
    clean = %{
      leftover_processes: [],
      leftover_ports: 0,
      leftover_ets_tables: 0,
      httpc_sessions: 0,
      httpc_handlers: 0,
      model_api: %{opened: 3, closed: 3}
    }

    assert Metrics.clean?(clean)

    for field <- [:leftover_ports, :leftover_ets_tables, :httpc_sessions, :httpc_handlers] do
      refute Metrics.clean?(Map.put(clean, field, 1))
    end

    refute Metrics.clean?(%{clean | leftover_processes: ["handler"]})
    refute Metrics.clean?(put_in(clean.model_api.closed, 2))
  end
end
