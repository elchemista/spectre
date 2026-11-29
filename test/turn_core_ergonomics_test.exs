defmodule SpectreTurnCoreErgonomicsTest.Actions do
  @moduledoc false

  def ping(args, ctx) do
    if pid = Keyword.get(ctx.opts, :test_pid), do: send(pid, {:ping_ran, args})
    {:ok, %{pong: true}}
  end

  def blocked(args, ctx) do
    if pid = Keyword.get(ctx.opts, :test_pid), do: send(pid, {:blocked_ran, args})
    {:ok, %{}}
  end

  def weird(args, ctx) do
    if pid = Keyword.get(ctx.opts, :test_pid), do: send(pid, {:weird_ran, args})
    {:ok, %{}}
  end
end

defmodule SpectreTurnCoreErgonomicsTest.Guards do
  @moduledoc false

  def veto(_action, _ctx), do: {:suppress, "not now"}
  def invalid(_action, _ctx), do: :nonsense
end

defmodule SpectreTurnCoreErgonomicsTest.Summarizer do
  @moduledoc false

  def fold(current, evicted) do
    evicted
    |> Enum.map(& &1.user)
    |> then(&Enum.join(List.wrap(current) ++ &1, "|"))
  end

  def boom(_current, _evicted), do: raise("summarizer exploded")
end

defmodule SpectreTurnCoreErgonomicsTest.Renderer do
  @moduledoc false

  def render(prompt, input, _ctx), do: "#{prompt}:#{input.text}"
end

defmodule SpectreTurnCoreErgonomicsTest.Agent do
  @moduledoc false

  use Spectre.Agent

  alias SpectreTurnCoreErgonomicsTest.Guards
  alias SpectreTurnCoreErgonomicsTest.Renderer
  alias SpectreTurnCoreErgonomicsTest.Summarizer

  router(via: [:regex], semantic_cache?: false, classification_log?: false)
  history(2, summary: {Summarizer, :fold})
  actions(SpectreTurnCoreErgonomicsTest.Actions)

  before_action(:blocked, run: {Guards, :veto})
  before_action(:weird, run: {Guards, :invalid})

  flow :ops do
    on :PING, regex: ~r/^ping$/i, cache: false do
      action(:ping, args: %{probe: true})
    end

    on :BLOCK, regex: ~r/^block$/i, cache: false do
      action(:blocked)
    end

    on :WEIRD, regex: ~r/^weird$/i, cache: false do
      action(:weird)
    end

    on :HELLO, regex: ~r/^hello$/i, cache: false do
      reply(:hello, renderer: {Renderer, :render})
    end
  end
end

defmodule SpectreTurnCoreErgonomicsTest.BoomAgent do
  @moduledoc false

  use Spectre.Agent

  alias SpectreTurnCoreErgonomicsTest.Renderer
  alias SpectreTurnCoreErgonomicsTest.Summarizer

  router(via: [:regex], semantic_cache?: false, classification_log?: false)
  history(1, summary: {Summarizer, :boom})

  flow :ops do
    on :HELLO, regex: ~r/^hello$/i, cache: false do
      reply(:hello, renderer: {Renderer, :render})
    end
  end
end

defmodule SpectreTurnCoreErgonomicsTest.PolicyAgent do
  @moduledoc false

  use Spectre.Agent

  router(via: [:regex], semantic_cache?: false, classification_log?: false)
  actions(SpectreTurnCoreErgonomicsTest.Actions)

  protect(:ping, with: :terms)

  policy :terms do
    accept(:ok_terms, regex: ~r/^yes$/i)
    reject(:no_terms, regex: ~r/^no$/i)
    attempts(2, then: :cancel_pending)
  end

  flow :ops do
    on :GUARDED, regex: ~r/^guarded$/i, cache: false do
      action :ping, args: %{probe: :guarded} do
        reply(:confirm_ping, renderer: {SpectreTurnCoreErgonomicsTest.Renderer, :render})
      end
    end
  end
end

defmodule SpectreTurnCoreErgonomicsTest do
  use ExUnit.Case

  alias Spectre.Router.LLMClassifier
  alias Spectre.Rule
  alias Spectre.State
  alias SpectreTurnCoreErgonomicsTest.Agent

  describe "before_action guards" do
    test "guards are compiled into the definition" do
      guards = Agent.__spectre_definition__().before_actions

      assert [%{action: :blocked}, %{action: :weird}] = guards
    end

    test "a guard without run: fails at compile time" do
      assert_raise KeyError, fn ->
        defmodule BadGuardAgent do
          use Spectre.Agent
          before_action(:anything, [])
        end
      end
    end

    test "activity_mounts cannot declare before_action guards" do
      assert_raise ArgumentError, ~r/activity_mount_before_action_not_supported/, fn ->
        defmodule BadGuardActivity do
          use Spectre.Activity, routes: true
          requires_action(:anything, mode: :read)
          before_action(:anything, run: {SpectreTurnCoreErgonomicsTest.Guards, :veto})
        end
      end
    end
  end

  describe "history summary" do
    test "the classifier prompt includes the rolling summary" do
      test_pid = self()

      model = fn prompt, _opts ->
        send(test_pid, {:classifier_prompt, prompt})
        {:ok, "HELP"}
      end

      rules = [Rule.new(%{label: :HELP, regex: ~r/help/})]

      assert {:ok, _route} =
               LLMClassifier.classify("help", [:HELP],
                 model: model,
                 spectre_rules: rules,
                 classifier_assigns: %{
                   state: %State{data: %{chat_summary: "user wants a website"}}
                 }
               )

      assert_received {:classifier_prompt, prompt}

      assert prompt =~
               "Conversation summary (older turns):\n<spectre-data trust=\"data\">user wants a website</spectre-data>"
    end
  end

  describe "Turn.Dispatcher" do
  end
end
