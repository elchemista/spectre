defmodule Spectre.Server.InferenceAccountingTest do
  use ExUnit.Case, async: false
  alias Spectre.Inference.ProviderEvent
  alias Spectre.Server
  alias Spectre.Server.InferenceBudget
  alias Spectre.Test.Processes
  alias __MODULE__, as: Probe

  defmodule Model do
    def complete(_, _) do
      send(Probe, :model_called)
      {:ok, %{text: "ok", usage: %{total_tokens: 4, cost: 1}}}
    end
  end

  defmodule Adapter do
    @behaviour Spectre.Inference.StreamAdapter
    def capabilities(_, opts) do
      base = [:stream, :pull_transport, :incremental_usage]
      MapSet.new(if opts[:mode] == "no-cost", do: base, else: [:cost_usage | base])
    end

    def open(_, opts) do
      send(Probe, :opened)

      events = [
        ProviderEvent.delta("ok", usage: %{input_tokens: 4, output_tokens: 1, total_tokens: 5}),
        ProviderEvent.new(:usage,
          usage: %{input_tokens: 4, output_tokens: 2, total_tokens: 6, cost: 1},
          usage_quality: :provider
        ),
        ProviderEvent.completed(%{text: "ok", usage: %{"input_tokens" => 2}},
          usage: %{output_tokens: 3, total_tokens: 7}
        )
      ]

      events =
        case opts[:mode] do
          "missing" ->
            [ProviderEvent.completed("ok")]

          "zero" ->
            [
              ProviderEvent.new(:usage, usage: %{total_tokens: 0, cost: 0}),
              ProviderEvent.completed("ok")
            ]

          _ ->
            events
        end

      {:ok, events, %{}}
    end

    def request_transport_item([event | rest]) do
      send(self(), {:event, event})
      {:ok, rest}
    end

    def handle_transport({:event, event}, state), do: {:ok, [event], state}
    def handle_transport(_, state), do: {:ignore, state}
    def cancel(_, _), do: send(Probe, :cancelled)
  end

  defmodule Job do
    use Spectre.Activity, prompt_root: "test/fixtures/canonical_prompts"
    def handle_start(_, ctx), do: generate(ctx, :safe, input: "activity")

    def handle_result(_, result, ctx) do
      send(Probe, {:job, result})
      complete(ctx, :done)
    end
  end

  defmodule Stack do
    use Spectre.Stack
    activity(:job, Job)
  end

  defmodule App do
    use Spectre.Server, prompt_root: "test/fixtures/canonical_prompts"
    def handle_call(:job, _, ctx), do: {:reply, :ok, start_activity(ctx, :job, %{})}

    def handle_flow(_, %{text: mode}, ctx) do
      send(Probe, {:summary, ctx.chat_summary})

      generate(ctx, :safe,
        stream: mode != "sync",
        preview: :off,
        stream_adapter: {Adapter, mode: mode}
      )
    end

    def handle_result(_, result, ctx) do
      send(Probe, {:result, result})
      respond(ctx, "handled")
    end
  end

  defmodule Agent do
    use Spectre.Agent, server: App, stack: Stack
    model(Model)
    router(strategies: [:regex], semantic_cache?: false)
    def fold(_, [%{user: "sync"}]), do: raise("summarizer failed")
    def fold(_, [turn]), do: turn.user <> " " <> turn.assistant
    history(1, summary: {__MODULE__, :fold})

    flow :probe do
      on(:run, regex: ~r/./)
    end
  end

  defmodule Classifier do
    def complete(_, _) do
      send(Probe, :classifier_called)
      nested = InferenceBudget.run(fn -> {:error, :nested_call_started} end)
      send(Probe, {:nested, nested})
      {:ok, %{text: "PRICE", usage: %{input_tokens: 60, output_tokens: 10, cost: 1}}}
    end
  end

  defmodule RoutedApp do
    use Spectre.Server

    def handle_flow(key, _, ctx) do
      send(Probe, {:routed, key})
      respond(ctx, "handled")
    end
  end

  defmodule RoutedAgent do
    use Spectre.Agent, server: RoutedApp, telemetry_handler: {Probe, :observe_agent}
    model(Classifier)
    router(via: [:regex, :llm_classifier], semantic_cache?: false)

    flow :shop do
      on(:PRICE, regex: ~r/^price$/)
      on(:OTHER, regex: ~r/^other$/)
    end
  end

  def observe_agent(event, _, _), do: send(Probe, {:agent_event, event})
  def observe(event, measurements, metadata), do: send(Probe, {event, measurements, metadata})

  setup do
    Process.register(self(), Probe)
    :ok
  end

  defp start(opts) do
    {:ok, pid} =
      Server.start_link(
        [
          agent: Agent,
          consumer: self(),
          identity: %{subject: "fixture"},
          telemetry_handler: {Probe, :observe}
        ]
        |> Keyword.merge(opts)
      )

    on_exit(fn -> Processes.stop(pid) end)
    pid
  end

  defp request(pid, mode) do
    assert {:ok, id} = Server.input(pid, mode)
    assert_receive {:result, result}, 3000
    assert_receive {Server, ^pid, {:response, ^id, "handled", _}}, 3000
    result
  end

  test "stream counters merge monotonically across events and payload, once per attempt" do
    pid = start(inference_budget: [max_tokens: 7, max_cost: 2])
    assert {:generated, %{inference: response}} = request(pid, "stream")
    assert_received :opened
    assert response.usage == %{input_tokens: 4, output_tokens: 3, total_tokens: 7, cost: 1}
    assert response.metadata.usage_quality == :provider
    assert is_integer(response.latency_ms)
    assert_receive {[:spectre, :inference, :stop], %{total_tokens: 7, cost: 1}, _}
    assert_receive {[:spectre, :server, :turn, :stop], %{duration_us: _}, %{scope: :root}}
    assert_receive {[:spectre, :server, :checkpoint, :stop], %{bytes: bytes}, _}
    assert bytes > 0
    assert_receive {[:spectre, :server, :queue], %{depth: 0}, _}
    assert_receive {[:spectre, :server, :worker, :stop], _, %{kind: :generate}}
    assert {:error, {:inference_budget_exceeded, :tokens}} = request(pid, "sync")
    refute_received :model_called
    assert %{total_tokens: 7, cost: 1} = Server.status(pid).inference_usage
  end

  test "explicit zero usage differs from unavailable counters" do
    pid = start(inference_budget: [max_tokens: 1, max_cost: 1])
    assert {:generated, %{inference: response}} = request(pid, "zero")
    assert response.usage == %{total_tokens: 0, cost: 0}
    assert_receive {[:spectre, :inference, :stop], %{total_tokens: 0, cost: 0}, _}
    assert %{unavailable: false} = Server.status(pid).inference_usage
  end

  test "a stream crossing a limit is cancelled before more output is released" do
    pid = start(inference_budget: [max_tokens: 5])
    assert {:error, {:inference_budget_exceeded, :tokens}} = request(pid, "stream")
    assert_receive :cancelled
    assert_receive {[:spectre, :inference, :exception], _, _}
    assert %{total_tokens: 6} = Server.status(pid).inference_usage
  end

  test "reject missing capability before open and block unmetered output" do
    pid = start(inference_budget: [max_cost: 2])
    assert {:error, :cost_usage_required} = request(pid, "no-cost")
    refute_received :opened
    assert {:error, :inference_usage_unavailable} = request(pid, "missing")
    assert_received :opened
    assert {:error, :inference_usage_unavailable} = request(pid, "sync")
    refute_received :model_called
  end

  @tag :tmp_dir
  test "usage and rolling summary survive cold restart and a failed fold", %{tmp_dir: dir} do
    opts = [inference_budget: [max_cost: 2], gam: [storage: {:disk, dir}]]
    pid = start(opts)
    assert {:generated, _} = request(pid, "stream")
    assert_receive {:summary, nil}
    assert {:generated, _} = request(pid, "sync")
    assert_receive {:summary, "stream handled"}
    assert_receive {[:spectre, :inference, :stop], %{total_tokens: 4, cost: 1}, _}
    assert_receive :model_called
    assert length(:sys.get_state(pid).history) == 1
    GenServer.stop(pid)
    restored = start(opts)
    assert {:error, {:inference_budget_exceeded, :cost}} = request(restored, "sync")
    assert_receive {:summary, "stream handled"}
    refute_received :model_called
  end

  test "routing keeps the Agent's telemetry handler when the Server supplies none" do
    pid = start_supervised!({Server, agent: RoutedAgent, consumer: self()})
    assert {:ok, _} = Server.input(pid, "how much is it")
    assert_receive {:routed, {:shop, :PRICE}}, 3000
    assert_received {:agent_event, [:spectre, :inference, :stop]}
  end

  test "model routing spends the same budget and reports to the Server's handler" do
    pid = start(agent: RoutedAgent, inference_budget: [max_tokens: 70])
    assert {:ok, _} = Server.input(pid, "how much is it")
    assert_receive {:routed, {:shop, :PRICE}}, 3000
    assert_receive {Server, ^pid, {:response, _, "handled", _}}, 3000
    assert_received :classifier_called
    assert_received {:nested, {:error, :inference_budget_busy}}

    assert_receive {[:spectre, :inference, :stop],
                    %{input_tokens: 60, output_tokens: 10, cost: 1}, %{purpose: _}}

    refute_received {:agent_event, [:spectre, :inference, :stop]}
    assert %{total_tokens: 70, cost: 1, unavailable: false} = Server.status(pid).inference_usage

    assert {:ok, _} = Server.input(pid, "how much is it now")
    assert_receive {Server, ^pid, {:response, _, "handled", _}}, 3000
    refute_received :classifier_called
    assert %{total_tokens: 70} = Server.status(pid).inference_usage

    # Local rules need no inference and keep working at the limit.
    assert {:ok, _} = Server.input(pid, "other")
    assert_receive {:routed, {:shop, :OTHER}}, 3000
    refute_received :classifier_called
  end

  test "only the meter owner can release it and a dead provider permits a retry" do
    token = make_ref()
    {provider, monitor} = spawn_monitor(fn -> Process.sleep(:infinity) end)

    state = %{
      workers: %{make_ref() => %{budget_token: token}},
      inference_usage: InferenceBudget.empty(),
      inference_limits: %{max_tokens: 4}
    }

    assert {:reply, :ok, state} = InferenceBudget.handle(state, token, provider, :begin)

    assert {:reply, :ok, state} =
             InferenceBudget.handle(state, token, provider, {:progress, %{total_tokens: 2}, nil})

    assert {:reply, {:error, :invalid_inference_meter}, ^state} =
             InferenceBudget.handle(state, token, self(), :release)

    Process.exit(provider, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^provider, :killed}, 2_000

    assert {:reply, :ok, state} = InferenceBudget.handle(state, token, self(), :begin)

    assert {:reply, :ok, state} =
             InferenceBudget.handle(
               state,
               token,
               self(),
               {:finish, %{total_tokens: 2}, :provider}
             )

    assert state.inference_usage.total_tokens == 4
  end

  test "activity budget is isolated from root and uses the same telemetry handler" do
    pid = start(inference_budget: [max_tokens: 4], activity_inference_budget: [max_tokens: 0])
    :ok = GenServer.call(pid, :job)
    assert_receive {:job, {:error, {:inference_budget_exceeded, :tokens}}}, 3000
    assert_receive {[:spectre, :server, :activity], _, %{event: :completed}}, 3000
    refute_received :model_called
    assert {:generated, _} = request(pid, "sync")
    assert_receive :model_called
  end
end
