defmodule SpectreStableReleaseRegressionTest.Guards do
  @moduledoc false

  def suppress(_action, _ctx), do: {:suppress, "blocked by provider guard"}
end

defmodule SpectreStableReleaseRegressionTest.GuardedAgent do
  @moduledoc false

  use Spectre.Agent

  before_action({:lens, :navigate},
    run: {SpectreStableReleaseRegressionTest.Guards, :suppress}
  )

  protect({:lens, :navigate}, with: :first_policy)
  protect({:lens, :navigate}, with: :second_policy)

  after_action({:lens, :navigate}, on: :delivered, run: :first_hook)
  after_action({:lens, :navigate}, on: :delivered, run: :second_hook)

  policy :first_policy do
    accept(:yes, regex: ~r/^yes$/)
  end

  policy :second_policy do
    accept(:yes, regex: ~r/^yes$/)
  end

  def first_hook(_result, _ctx), do: :ok
  def second_hook(_result, _ctx), do: :ok
end

defmodule SpectreStableReleaseRegressionTest.AllGuardAgent do
  @moduledoc false

  use Spectre.Agent

  before_action(:all,
    run: {SpectreStableReleaseRegressionTest.Guards, :suppress}
  )
end

defmodule SpectreStableReleaseRegressionTest.NonportableAgent do
  @moduledoc false

  use Spectre.Agent

  router(via: [:regex], semantic_cache?: false, classification_log?: false)

  flow :regression do
    on :BAD_STATE, regex: ~r/^bad state$/ do
      run(:put_nonportable_state)
    end
  end

  def put_nonportable_state(input, ctx) do
    state = %{ctx.state | data: Map.put(ctx.state.data, :worker, self())}
    {:ok, %Spectre.Result{input: input, route: ctx.route, state: state, reply_text: "bad"}}
  end
end

defmodule SpectreStableReleaseRegressionTest.DispatcherActions do
  @moduledoc false

  def step(args, ctx) do
    send(Keyword.fetch!(ctx.opts, :test_pid), {:dispatcher_step, args.step})
    {:ok, args}
  end
end

defmodule SpectreStableReleaseRegressionTest.DispatcherAgent do
  @moduledoc false

  use Spectre.Agent
  actions(SpectreStableReleaseRegressionTest.DispatcherActions)
end

defmodule SpectreStableReleaseRegressionTest.Embedding do
  @moduledoc false
  @behaviour Spectre.Classifier.Embedding

  @impl true
  def load(_model, _opts), do: {:ok, 2}

  @impl true
  def embed(text, opts) do
    send(Keyword.fetch!(opts, :test_pid), {:embedding_regression_call, text})
    {:ok, [1.0, 0.0]}
  end
end

defmodule SpectreStableReleaseRegressionTest.EmbeddingAgent do
  @moduledoc false

  use Spectre.Agent

  embedding(SpectreStableReleaseRegressionTest.Embedding)
  router(via: [:embedding], semantic_cache?: false, classification_log?: false)

  flow :embedding_cache do
    on :CACHED_EXAMPLE, embedding: ["fixed rule example"] do
      reply(:cached_example)
    end
  end
end

defmodule SpectreStableReleaseRegressionTest do
  use ExUnit.Case, async: false

  alias Spectre.Operation.Budget
  alias Spectre.Router.Arbitration
  alias Spectre.Router.Arbitrators.Default
  alias Spectre.Router.Candidate
  alias Spectre.Router.SemanticCache
  alias Spectre.State
  alias SpectreStableReleaseRegressionTest.EmbeddingAgent
  alias SpectreStableReleaseRegressionTest.GuardedAgent

  test "protect and after_action metadata retain declaration order" do
    definition = GuardedAgent.__spectre_definition__()

    assert Enum.map(definition.protections, & &1.policy) == [:first_policy, :second_policy]
    assert Enum.map(definition.after_actions, & &1.run) == [:first_hook, :second_hook]
  end

  test "semantic-cache evidence outranks bag similarity" do
    semantic = candidate(:CACHE, :semantic_cache_search, 0.91)
    bag = candidate(:BAG, :bag, 0.99)

    arbitration = %Arbitration{
      input: Spectre.Input.new("cached"),
      state: %State{},
      rules: [],
      labels: [:CACHE, :BAG],
      candidates: [bag, semantic]
    }

    assert {:ok, route} = Default.decide(arbitration, conflict: :best)
    assert route.label == :CACHE
    assert route.strategy == :semantic_cache_search
  end

  test "rule-example embeddings are reused across requests" do
    namespace = make_ref()

    opts = [
      test_pid: self(),
      embedding_cache_namespace: namespace,
      embedding_example_cache_capacity: 8
    ]

    assert {:ok, first} = Spectre.Router.evaluate(EmbeddingAgent, "first query", opts)
    assert first.label == :CACHED_EXAMPLE
    assert_receive {:embedding_regression_call, "first query"}
    assert_receive {:embedding_regression_call, "fixed rule example"}

    assert {:ok, second} = Spectre.Router.evaluate(EmbeddingAgent, "second query", opts)
    assert second.label == :CACHED_EXAMPLE
    assert_receive {:embedding_regression_call, "second query"}
    refute_receive {:embedding_regression_call, "fixed rule example"}, 50
  end

  test "stable API edge contracts fail closed and match their docs" do
    assert :centroid in Spectre.Classifier.artifact_schema_atoms()

    assert %Spectre.Route{label: :hello, accepted?: true} =
             Spectre.Route.new(label: :hello, accepted?: true)

    assert_raise ArgumentError, ~r/unknown operational budget key/, fn ->
      Budget.new(steps: 2, typo_limit: 1)
    end

    assert_raise ArgumentError, ~r/unknown operational budget consumption/, fn ->
      Budget.new(limits: %{attempts: 2}, consumed: %{attemps: 1})
    end

    assert {:skip, :invalid_agent} =
             SemanticCache.learn_eligibility(:not_an_agent, %{
               label: :ROUTE,
               accepted?: true,
               strategy: :llm_classifier
             })
  end

  test "history limits and summarizer callbacks are validated at compile time" do
    suffix = System.unique_integer([:positive, :monotonic])

    assert_raise ArgumentError, ~r/invalid_history_limit/, fn ->
      Code.compile_string("""
      defmodule SpectreInvalidHistory#{suffix} do
        use Spectre.Agent
        history(-1)
      end
      """)
    end

    assert_raise ArgumentError, ~r/invalid_history_summarizer/, fn ->
      Code.compile_string("""
      defmodule SpectreInvalidSummarizer#{suffix} do
        use Spectre.Agent
        history(2, summary: {String, :definitely_missing})
      end
      """)
    end
  end

  defp candidate(label, provider, score) do
    Candidate.new(%{
      label: label,
      provider: provider,
      score: score,
      margin: 0.2,
      strength: :medium,
      accepted?: true,
      handler: {:reply, label, []},
      scope: :agent
    })
  end
end
