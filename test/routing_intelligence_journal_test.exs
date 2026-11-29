defmodule SpectreRoutingIntelligenceTest.LocalClassifier do
  @moduledoc false

  def classify(text, opts) do
    notify(opts, {:routing_intelligence_local, text})

    case text do
      "local request" ->
        {:ok,
         %{
           label: :LOCAL,
           accepted?: true,
           confidence: 0.99,
           margin: 0.4,
           strategy: :local_classifier
         }}

      "uncertain request" ->
        {:ok,
         %{
           label: :LOCAL,
           accepted?: false,
           confidence: 0.55,
           margin: 0.01,
           strategy: :local_classifier
         }}

      _text ->
        {:error, :no_local_match}
    end
  end

  defp notify(opts, message) do
    if pid = Keyword.get(opts, :test_pid), do: send(pid, message)
    :ok
  end
end

defmodule SpectreRoutingIntelligenceTest.ClassifierLLM do
  @moduledoc false
  @behaviour Spectre.LLM

  @impl Spectre.LLM
  def complete(prompt, opts) do
    if pid = Keyword.get(opts, :test_pid) do
      send(pid, {:routing_intelligence_llm, prompt, opts})
    end

    cond do
      prompt =~ "malformed response" -> {:ok, "LOCAL and LLM_ROUTE"}
      prompt =~ "fenced response" -> {:ok, "```text\nLLM_ROUTE\n```"}
      true -> {:ok, "LLM_ROUTE"}
    end
  end
end

defmodule SpectreRoutingIntelligenceTest.Renderer do
  @moduledoc false

  def render(prompt, input, _ctx), do: "#{prompt}:#{input.text}"
end

defmodule SpectreRoutingIntelligenceTest.Agent do
  @moduledoc false

  use Spectre.Agent

  classifier(SpectreRoutingIntelligenceTest.ClassifierLLM,
    local: SpectreRoutingIntelligenceTest.LocalClassifier,
    llm_opts: [max_tokens: 6]
  )

  router(via: [:regex, :classifier, :llm_classifier], classification_log?: false)

  interrupt :HELP, regex: ~r/^help$/i do
    reply(:help, renderer: {SpectreRoutingIntelligenceTest.Renderer, :render})
  end

  flow :conversation do
    on :LOCAL, via: [:classifier, :llm_classifier] do
      reply(:local, renderer: {SpectreRoutingIntelligenceTest.Renderer, :render})
    end

    on :LLM_ROUTE, via: [:llm_classifier] do
      reply(:llm, renderer: {SpectreRoutingIntelligenceTest.Renderer, :render})
    end
  end
end

defmodule SpectreRoutingIntelligenceTest.RestrictedAgent do
  @moduledoc false

  use Spectre.Agent

  classifier(SpectreRoutingIntelligenceTest.ClassifierLLM,
    local: SpectreRoutingIntelligenceTest.LocalClassifier
  )

  router(via: [:classifier, :llm_classifier], classification_log?: false)

  flow :conversation do
    on :CLASSIFIER_ONLY, via: [:classifier] do
      reply(:classifier_only, renderer: {SpectreRoutingIntelligenceTest.Renderer, :render})
    end
  end
end

defmodule SpectreRoutingIntelligenceTest.JournalStore do
  @moduledoc false
  @behaviour Spectre.Journal.Store

  @impl Spectre.Journal.Store
  def append(record, opts) do
    if pid = Keyword.get(opts, :pid), do: send(pid, {:routing_journal, record, opts})
    Keyword.get(opts, :reply, :ok)
  end
end

defmodule SpectreRoutingIntelligenceTest.JournalAgent do
  @moduledoc false

  use Spectre.Agent

  journal(SpectreRoutingIntelligenceTest.JournalStore,
    events: [:routing],
    mode: :sync,
    include_input: false
  )

  router(via: [:regex], classification_log?: false)

  flow :conversation do
    on :HELLO, regex: ~r/^hello$/i do
      reply(:hello, renderer: {SpectreRoutingIntelligenceTest.Renderer, :render})
    end
  end
end

defmodule SpectreRoutingIntelligenceTest.JournalDisabledAgent do
  @moduledoc false

  use Spectre.Agent
  journal(false)
end

defmodule SpectreRoutingIntelligenceTest do
  use ExUnit.Case, async: true

  alias Spectre.Router.LLMClassifier

  describe "classifier and LLM routing" do
    test "an empty label set never invokes the model" do
      assert {:error, :no_llm_classifier_labels} =
               LLMClassifier.classify("anything", [],
                 model: SpectreRoutingIntelligenceTest.ClassifierLLM,
                 test_pid: self()
               )

      refute_received {:routing_intelligence_llm, _prompt, _opts}
    end
  end

  describe "routing journal" do
    test "the DSL stores an opt-in journal configuration" do
      assert Keyword.fetch!(
               SpectreRoutingIntelligenceTest.JournalAgent.__spectre_config__(),
               :journal
             ) ==
               {SpectreRoutingIntelligenceTest.JournalStore,
                [events: [:routing], mode: :sync, include_input: false]}
    end

    test "the DSL can disable an application-level journal default" do
      assert Keyword.fetch!(
               SpectreRoutingIntelligenceTest.JournalDisabledAgent.__spectre_config__(),
               :journal
             ) == false
    end
  end
end
