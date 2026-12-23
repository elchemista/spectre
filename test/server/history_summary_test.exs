defmodule Spectre.Server.HistorySummaryTest do
  use ExUnit.Case, async: false
  alias __MODULE__, as: Probe
  alias Spectre.Server

  defmodule Model do
    def complete(_, _) do
      send(Probe, {:model, self()})
      Process.sleep(:infinity)
    end
  end

  defmodule App do
    use Spectre.Server, prompt_root: "test/fixtures/canonical_prompts"

    def handle_flow(_, %{text: "wait"}, ctx),
      do: ctx |> await_reply(:answer, timeout: 60_000) |> generate(:safe, input: "x")

    def handle_flow(_, input, ctx) do
      send(Probe, {:turn, input.text, ctx.chat_summary})
      respond(ctx, "ok")
    end
  end

  defmodule Agent do
    use Spectre.Agent, server: App
    model(Model)
    router(strategies: [:regex], semantic_cache?: false)
    history(1, summary: {__MODULE__, :fold})

    def fold(current, turns) do
      send(Probe, {:fold, self(), current, Enum.map(turns, & &1.user)})

      receive do
        {:summary, value} -> value
      end
    end

    flow :probe do
      on(:run, regex: ~r/./)
    end
  end

  setup do
    Process.register(self(), Probe)
    :ok
  end

  defp start(opts \\ []) do
    {:ok, pid} =
      [agent: Agent, consumer: self(), identity: %{subject: "fixture"}]
      |> Keyword.merge(opts)
      |> Server.start_link()

    on_exit(fn -> Spectre.Test.Processes.stop(pid) end)
    pid
  end

  defp history(pid), do: Enum.map(:sys.get_state(pid).history, & &1.user)

  defp first_turn(pid) do
    {:ok, _} = Server.input(pid, "one")
    assert_receive {:turn, "one", nil}, 3_000
    assert history(pid) == ["one"]
    assert_receive {Server, ^pid, {:response, _, "ok", _}}, 3_000
  end

  test "a slow summarizer leaves the Server responsive and finishes before the turn" do
    pid = start()
    first_turn(pid)
    assert {:ok, _} = Server.input(pid, "two")
    assert_receive {:fold, worker, nil, ["one"]}, 3_000
    refute worker == pid
    assert %{busy: true} = Server.status(pid)
    refute_received {:turn, "two", _}
    send(worker, {:summary, "folded"})
    assert_receive {:turn, "two", "folded"}, 3_000
    assert history(pid) == ["two"]
  end

  test "a summarizer timeout keeps the previous summary and continues the turn" do
    pid = start(worker_timeout: 300)
    first_turn(pid)
    {:ok, _} = Server.input(pid, "two")
    assert_receive {:fold, worker, nil, ["one"]}, 3_000
    assert_receive {:turn, "two", nil}, 3_000
    assert history(pid) == ["two"]
    refute Process.alive?(worker)
  end

  test "cancelling during a fold hands its entries to the next turn" do
    pid = start()
    first_turn(pid)
    {:ok, id} = Server.input(pid, "two")
    assert_receive {:fold, _, nil, ["one"]}, 3_000
    Server.cancel(pid, id)
    {:ok, _} = Server.input(pid, "three")
    assert_receive {:fold, worker, nil, ["one", "two"]}, 3_000
    send(worker, {:summary, "folded"})
    assert_receive {:turn, "three", "folded"}, 3_000
    assert history(pid) == ["three"]
  end

  @tag :tmp_dir
  test "a restart during a fold runs it again with the same entries", %{tmp_dir: dir} do
    opts = [gam: [storage: {:disk, dir}]]
    pid = start(opts)
    first_turn(pid)
    {:ok, _} = Server.input(pid, "two")
    assert_receive {:fold, _, nil, ["one"]}, 3_000
    GenServer.stop(pid)
    restored = start(opts)
    assert_receive {:fold, worker, nil, ["one"]}, 3_000
    send(worker, {:summary, "folded"})
    assert_receive {:turn, "two", "folded"}, 3_000
    assert history(restored) == ["two"]
    assert_receive {Server, ^restored, {:response, _, "ok", _}}, 3_000
  end

  @tag :tmp_dir
  test "a reply wait keeps its deadline when a sibling command is interrupted", %{tmp_dir: dir} do
    opts = [gam: [storage: {:disk, dir}]]
    pid = start(opts)
    {:ok, _} = Server.input(pid, "wait")
    assert_receive {:model, _}, 3_000
    deadline = :sys.get_state(pid).pending[:answer].deadline
    GenServer.stop(pid)
    Process.sleep(20)
    assert :sys.get_state(start(opts)).pending[:answer].deadline == deadline
  end
end
