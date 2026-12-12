defmodule Spectre.Agent do
  @moduledoc """
  Declarative recognition for Spectre agents.

  In 0.4, the Agent binds a Stack and a Server callback module. It declares
  classifiers, routing strategies, flows and intent examples; application
  behaviour lives in ordinary `Spectre.Server` callbacks.

      defmodule MyApp.SupportAgent do
        use Spectre.Agent, stack: MyApp.AI, server: MyApp.SupportServer

        classifier :llm, MyApp.IntentModel
        router strategies: [:regex, :intent_dataset, :llm_classifier]

        flow :support, defaults: [collect_intent: true] do
          on :pricing, regex: ~r/^pricing$/i
          on :delete_account, regex: ~r/^delete my account$/i,
            protected: true, collect_intent: false
        end
      end

  The referenced Stack, Server and model are application-supplied. Bodyless
  routes dispatch to `c:Spectre.Server.handle_flow/3`; unresolved recognition
  reaches `handle_flow(:unmatched, input, ctx)`. Classifiers may differ from
  the generation model. IntentDataset collection and vector lookup remain
  distinct: useful labelled text does not need a vector until vector search.

  A route's `protected: true` does not grant authority. The Server proposes a
  concrete consequence through the host GAM binding; `ExGAM` admits and
  records acts before executors receive capability. See the GAM and 0.4
  migration guides and the
  [GAM manifesto](https://spectre.guide/en/governed-act-model).

  Applications implement conversation and governed commands in their Server callbacks.
  """

  import Spectre.Agent.AST, only: [calls: 1, eval_opts: 2, eval_value: 2]

  alias Spectre.Activity.Mount
  alias Spectre.Agent.{Actions, Compiler, Options, Rules}
  alias Spectre.Definition
  alias Spectre.Prompt.Operation

  @doc """
  Imports the DSL and initializes compile-time metadata for an agent module.

  Options are stored as runtime configuration and are later exposed through
  generated `__spectre_*__` functions. This is why the DSL can stay
  declarative: all route and policy data is compiled once, then interpreted by
  the runtime.

  `server:` points to the callback module. `stack:` opts into installed
  packages. `services:` selects an installation for a behaviour when there
  are multiple providers. `id:` defaults to this module, and `version:`
  defaults to `1`.

      defmodule MyApp.SupportAgent do
        use Spectre.Agent,
          stack: MyApp.AI,
          server: MyApp.SupportServer
      end
  """
  @spec __using__(Macro.t()) :: Macro.t()
  defmacro __using__(opts) do
    Compiler.setup!(__CALLER__.module, eval_opts(opts, __CALLER__))

    quote do
      import Spectre.Agent
      @before_compile Spectre.Agent
    end
  end

  @doc """
  Mounts a reusable `Spectre.Activity` inside an Agent.

  `as:` assigns the local scope identifier. `bind:` maps logical Activity action
  requirements to concrete actions owned by the Agent.
  `governed:` restricts a mounted Server to host-configured operations.

      activity MyApp.Activities.Research,
        as: :research,
        bind: [search: :web_search, publish: :publish_report],
        governed: [:publish_report]
  """
  @spec activity(Macro.t(), Macro.t()) :: Macro.t()
  defmacro activity(module, opts \\ []) do
    caller = __CALLER__
    module = Macro.expand(module, caller)
    opts = eval_opts(opts, caller)
    Code.ensure_compiled!(module)
    definition = Definition.fetch!(module)

    if definition.kind != :activity_mount do
      raise ArgumentError,
            "activity expects a module using Spectre.Activity, got: #{inspect(module)}"
    end

    mount = Mount.new(module, definition, opts)

    quote do
      @spectre_activity_mounts unquote(Macro.escape(mount))
    end
  end

  @doc """
  Adds a typed prompt fragment to the current Agent or Activity scope.

      inject :company_identity, into: :instructions, position: :start
  """
  @spec inject(Macro.t(), Macro.t()) :: Macro.t()
  defmacro inject(id, opts \\ []) do
    opts =
      opts
      |> eval_opts(__CALLER__)
      |> Keyword.put_new(:source_line, __CALLER__.line)

    operation = Operation.new(Macro.expand(id, __CALLER__), opts)

    quote do
      @spectre_injections unquote(Macro.escape(operation))
    end
  end

  @doc """
  Declares a logical action that must be bound when a reusable Activity is
  mounted.

      requires_action :search, mode: :read
  """
  @spec requires_action(Macro.t(), Macro.t()) :: Macro.t()
  defmacro requires_action(name, opts \\ []) do
    Actions.requirement(:action, name, opts, __CALLER__)
  end

  @doc """
  Alias for `requires_action/2` using tool-oriented terminology.
  """
  @spec requires_tool(Macro.t(), Macro.t()) :: Macro.t()
  defmacro requires_tool(name, opts \\ []) do
    Actions.requirement(:action, name, opts, __CALLER__)
  end

  @doc """
  Declares an immutable Agent operation required by a reusable Activity.

  Operations are resolved from the host Agent registry. An Activity can reference
  their stable identifiers, but cannot register executors or inject executable
  callbacks.

      requires_operation :read_logs
  """
  @spec requires_operation(Macro.t(), Macro.t()) :: Macro.t()
  defmacro requires_operation(name, opts \\ []) do
    Actions.requirement(:operation, name, opts, __CALLER__)
  end

  @doc """
  Configures the action adapter and optional action-level protections/hooks.

  Use the block form when the action module should be declared next to its
  lifecycle policy. This keeps side-effect boundaries visible in the agent file
  while the actual implementation remains in the action module.

      actions MyApp.ProjectActions do
        protect :delete_project, with: :confirm_delete
        after_action :delete_project, on: :delivered, run: :audit_delete
      end
  """
  @spec actions(Macro.t(), Macro.t()) :: Macro.t()
  defmacro actions(module, opts \\ []) do
    module = Macro.expand(module, __CALLER__)
    {block, opts} = Keyword.pop(opts, :do)
    opts = eval_opts(opts, __CALLER__)

    if block do
      Actions.configure(module, opts, block, __CALLER__)
    else
      quote bind_quoted: [module: module, opts: opts] do
        @spectre_config Keyword.put(@spectre_config, :actions, {module, opts})
      end
    end
  end

  @doc """
  Block-form variant for `actions/2`.
  """
  @spec actions(Macro.t(), Macro.t(), Macro.t()) :: Macro.t()
  defmacro actions(module, opts, do: block) do
    module = Macro.expand(module, __CALLER__)
    opts = eval_opts(opts, __CALLER__)

    Actions.configure(module, opts, block, __CALLER__)
  end

  @doc """
  Registers an action provider under a stable identifier.

  This is the low-level port used by optional Spectre libraries. Applications
  using an ordinary Elixir module can keep the shorter `actions/2` DSL.

      action_provider :browser, MyApp.BrowserProvider
      action_provider {:mcp, :github}, MyApp.GitHubProvider
  """
  @spec action_provider(Macro.t(), Macro.t(), Macro.t()) :: Macro.t()
  defmacro action_provider(id, module, opts \\ []) do
    Actions.provider(id, module, opts, __CALLER__)
  end

  @doc """
  Registers an application operation for Work, Vigil and external controllers.

  The executor is a stable module or `{module, function}` reference. Runtime
  inputs and outputs are validated against this immutable registry entry;
  models and planners cannot inject executable modules or arbitrary MFAs.

      operation :read_logs, {MyApp.Operations, :read_logs},
        input: :map,
        output: :map,
        side_effect: :none,
        timeout: 15_000
  """
  @spec operation(Macro.t(), Macro.t(), Macro.t()) :: Macro.t()
  defmacro operation(id, executor, opts \\ []) do
    Actions.operation(id, executor, opts, __CALLER__)
  end

  @doc """
  Configures the provider-neutral action planner port.

  Optional libraries normally mount this through their own DSL, for example
  `use Spectre.Kinetic`. The explicit form is useful for application-specific
  planners.
  """
  @spec action_planner(Macro.t(), Macro.t()) :: Macro.t()
  defmacro action_planner(module, opts \\ []) do
    module = Macro.expand(module, __CALLER__)
    opts = eval_opts(opts, __CALLER__)

    unless is_atom(module) and not is_nil(module),
      do: raise(ArgumentError, "action planner must be a module")

    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "action planner options must be a keyword list")

    put_adapter(:action_planner, module, opts)
  end

  @doc """
  Configures the LLM adapter used by `ask/2`.

  By default Spectre calls `complete(prompt, opts)` on the adapter. Use
  `with:` or `function:` when the adapter exposes a different function name.

      model MyApp.OpenAIAdapter, with: :complete_chat, model: "gpt-4.1-mini"
  """
  @spec model(Macro.t(), Macro.t()) :: Macro.t()
  defmacro model(adapter, opts \\ []) do
    adapter = Macro.expand(adapter, __CALLER__)
    opts = eval_opts(opts, __CALLER__)
    function = Keyword.get(opts, :function, Keyword.get(opts, :with, :complete))
    model = {adapter, function, Keyword.drop(opts, [:function, :with])}

    quote do
      @spectre_config Keyword.put(@spectre_config, :model, unquote(Macro.escape(model)))
    end
  end

  @doc """
  Configures classifier adapters.

  The first argument is the LLM adapter used only by `:llm_classifier`
  arbitration. `local:` configures the local classifier adapter used by the
  `:classifier` router strategy.

      classifier MyApp.SmallLLM,
        model: "small",
        prompt: &MyApp.ClassifierPrompt.build/1,
        llm_opts: [temperature: 0.0, max_tokens: 8],
        local: MyApp.LocalClassifier,
        artifact_dir: "priv/spectre/support"
  """
  @spec classifier(Macro.t(), Macro.t()) :: Macro.t()
  defmacro classifier(adapter, opts \\ [])

  defmacro classifier(kind, adapter) when kind in [:local, :llm] do
    named_classifier(kind, adapter, [], __CALLER__)
  end

  defmacro classifier(adapter, opts) do
    adapter = Macro.expand(adapter, __CALLER__)
    opts = eval_opts(opts, __CALLER__)
    classifier = Options.classifier(adapter, opts)

    quote do
      @spectre_named_classifiers false
      @spectre_config Keyword.put(
                        @spectre_config,
                        :classifier,
                        unquote(Macro.escape(classifier))
                      )
    end
  end

  @doc "Declares a local or LLM classifier independently of the response model."
  @spec classifier(Macro.t(), Macro.t(), Macro.t()) :: Macro.t()
  defmacro classifier(kind, adapter, opts) when kind in [:local, :llm] do
    named_classifier(kind, adapter, opts, __CALLER__)
  end

  @spec named_classifier(:local | :llm, Macro.t(), Macro.t(), Macro.Env.t()) :: Macro.t()
  defp named_classifier(kind, adapter, opts, caller) do
    adapter = Macro.expand(adapter, caller)
    opts = eval_opts(opts, caller)

    binding = Options.named_classifier(kind, adapter, opts)

    quote do
      @spectre_named_classifiers true
      @spectre_config Keyword.update(
                        @spectre_config,
                        :classifier,
                        unquote(Macro.escape(binding)),
                        &Keyword.merge(&1, unquote(Macro.escape(binding)))
                      )
    end
  end

  @doc """
  Configures a structured agent journal store.

  Journaling is opt-in and excludes input/reply content by default. The
  monitoring default is asynchronous warning mode; use synchronous error mode
  only when a failed append must fail the turn.

      journal MyApp.SpectreJournal,
        events: [:routing, :arbitration],
        mode: :async,
        on_error: :warn,
        include_input: false

  `journal(false)` explicitly disables an application-level default for this
  agent.
  """
  @spec journal(Macro.t(), Macro.t()) :: Macro.t()
  defmacro journal(store, opts \\ [])

  defmacro journal(false, _opts) do
    quote do
      @spectre_config Keyword.put(@spectre_config, :journal, false)
    end
  end

  defmacro journal(store, opts) do
    store = Macro.expand(store, __CALLER__)
    opts = eval_opts(opts, __CALLER__)

    put_adapter(:journal, store, opts)
  end

  @doc """
  Configures a state adapter used to load and persist conversation state.

  State adapters keep storage outside the domain runtime. They may implement
  `load/3` and `persist/4` for agent-aware calls, or the smaller `load/2` and
  `persist/2` callbacks for simpler applications.

      state MyApp.AgentStateStore
  """
  @spec state(Macro.t()) :: Macro.t()
  defmacro state(module) do
    module = Macro.expand(module, __CALLER__)

    quote bind_quoted: [module: module] do
      @spectre_config Keyword.put(@spectre_config, :state, module)
    end
  end

  @doc """
  Configures a memory adapter used to recall and remember conversation context.

  Memory is intentionally separate from state: state is the authoritative
  machine state for routing and policies, while memory is contextual material
  that prompts or adapters may use.

      memory MyApp.AgentMemory
  """
  @spec memory(Macro.t()) :: Macro.t()
  defmacro memory(module) do
    module = Macro.expand(module, __CALLER__)

    quote bind_quoted: [module: module] do
      @spectre_config Keyword.put(@spectre_config, :memory, module)
    end
  end

  @doc """
  Appends an optional handler to the pre-route turn pipeline.

  Handlers run in declaration order after an already-open Spectre policy and
  before ordinary routing. They return `:cont` to preserve the pipeline or a
  typed reply to own the turn. This is a dependency-free integration point for
  external runtimes; memory, actions, prompts, input, and telemetry retain
  their narrower dedicated boundaries.

      turn_handler MyApp.ActiveWorkflow, namespace: :support
  """
  @spec turn_handler(Macro.t(), Macro.t()) :: Macro.t()
  defmacro turn_handler(handler, opts \\ []) do
    handler = Macro.expand(handler, __CALLER__)
    opts = eval_opts(opts, __CALLER__)
    handler_spec = {handler, opts}

    quote bind_quoted: [handler_spec: handler_spec] do
      handlers =
        case Keyword.get(@spectre_config, :turn_handlers, []) do
          current when is_list(current) -> current ++ [handler_spec]
          _disabled_or_invalid -> [handler_spec]
        end

      @spectre_config Keyword.put(@spectre_config, :turn_handlers, handlers)
    end
  end

  @doc "Adds an ordered handler before ordinary routing; foreground pending has precedence."
  @spec pre_route_handler(Macro.t(), Macro.t()) :: Macro.t()
  defmacro pre_route_handler(handler, opts \\ []) do
    quote do
      turn_handler(unquote(handler), unquote(opts))
    end
  end

  @doc "Replaces or disables the pre-route handler pipeline."
  @spec pre_route_handlers(Macro.t()) :: Macro.t()
  defmacro pre_route_handlers(handlers) do
    quote do
      turn_handlers(unquote(handlers))
    end
  end

  @doc """
  Replaces the complete turn-handler pipeline or disables it with `false`.

      turn_handlers [
        MyApp.FirstIntegration,
        {MyApp.SecondIntegration, namespace: :support}
      ]

      turn_handlers false
  """
  @spec turn_handlers(Macro.t()) :: Macro.t()
  defmacro turn_handlers(handlers) do
    handlers = eval_opts(handlers, __CALLER__)

    quote bind_quoted: [handlers: handlers] do
      @spectre_config Keyword.put(@spectre_config, :turn_handlers, handlers)
    end
  end

  @doc """
  Declares an input normalization pipeline using plug syntax.

  Input plugs run before state, routing, and policy handling. This makes
  downstream decisions work with one normalized internal shape rather than each
  router plug parsing raw host input differently.

      input_pipeline do
        plug Spectre.Input.Plugs.NormalizeText, trim?: true, case: :downcase
      end

  You can also pass an already-built plug spec list:

      input_pipeline [
        {Spectre.Input.Plugs.NormalizeText, trim?: true}
      ]
  """
  @spec input_pipeline(Macro.t()) :: Macro.t()
  defmacro input_pipeline(do: block) do
    put_input_pipeline(parse_input_pipeline(block, __CALLER__))
  end

  defmacro input_pipeline(specs) do
    put_input_pipeline(eval_opts(specs, __CALLER__))
  end

  @spec put_input_pipeline([term()]) :: Macro.t()
  defp put_input_pipeline(specs) do
    quote do
      @spectre_config Keyword.put(
                        @spectre_config,
                        :input_pipeline,
                        unquote(Macro.escape(specs))
                      )
    end
  end

  @spec parse_input_pipeline(Macro.t(), Macro.Env.t()) :: [module() | {module(), keyword()}]
  defp parse_input_pipeline(block, caller) do
    block
    |> calls()
    |> Enum.map(fn
      {:plug, _meta, [module]} ->
        Macro.expand(module, caller)

      {:plug, _meta, [module, opts]} ->
        {Macro.expand(module, caller), eval_opts(opts, caller)}

      other ->
        raise ArgumentError, "invalid input pipeline declaration: #{Macro.to_string(other)}"
    end)
  end

  @doc """
  Configures the maximum lifetime for a supervised session.

      shutdown :timer.minutes(30)
  """
  @spec shutdown(Macro.t()) :: Macro.t()
  defmacro shutdown(timeout) do
    quote bind_quoted: [timeout: timeout] do
      @spectre_config Keyword.put(@spectre_config, :shutdown, timeout)
    end
  end

  @doc """
  Configures idle timeout for a supervised session.

      idle :timer.minutes(5)
  """
  @spec idle(Macro.t()) :: Macro.t()
  defmacro idle(timeout) do
    quote bind_quoted: [timeout: timeout] do
      @spectre_config Keyword.put(@spectre_config, :idle, timeout)
    end
  end

  @doc """
  Configures how many completed turns are stored in chat history.

      history 50

  With `summary:`, turns evicted from the window are folded into a rolling
  summary kept under `state.data.chat_summary` instead of being dropped. The
  summarizer receives `(current_summary_or_nil, evicted_entries)` and returns
  the new summary string; on error the previous summary is kept and the
  entries are dropped as before.

      history 50, summary: {MyApp.Chat, :compact}
  """
  @spec history(Macro.t(), Macro.t()) :: Macro.t()
  defmacro history(limit, opts \\ []) do
    opts = eval_opts(opts, __CALLER__)

    quote bind_quoted: [limit: limit, opts: opts] do
      @spectre_config Keyword.put(@spectre_config, :history, limit)

      if summary = Keyword.get(opts, :summary) do
        @spectre_config Keyword.put(@spectre_config, :history_summary, summary)
      end
    end
  end

  @doc """
  Configures the prompt used by `Spectre.Monitor` failure fallback text.

      fail :agent_failure_reply
  """
  @spec fail(Macro.t(), Macro.t()) :: Macro.t()
  defmacro fail(prompt, opts \\ []) do
    prompt = Macro.expand(prompt, __CALLER__)
    opts = eval_opts(opts, __CALLER__)

    quote bind_quoted: [prompt: prompt, opts: opts] do
      @spectre_config Keyword.put(@spectre_config, :fail, {prompt, opts})
    end
  end

  @doc """
  Configures the deterministic reply returned when another protected action is
  requested while an externally resolved approval is still open.

      approval_pending_reply :approval_pending
  """
  @spec approval_pending_reply(Macro.t(), Macro.t()) :: Macro.t()
  defmacro approval_pending_reply(prompt, opts \\ []) do
    prompt = Macro.expand(prompt, __CALLER__)
    opts = eval_opts(opts, __CALLER__)

    quote bind_quoted: [prompt: prompt, opts: opts] do
      @spectre_config Keyword.put(@spectre_config, :approval_pending_reply, {prompt, opts})
    end
  end

  @doc """
  Configures router behavior for the agent.

  `via:` is the common path: it expands into router plugs and then appends the
  arbitration and terminalization steps. Use `pipeline:` only when the agent
  needs a fully custom router pipeline.

      router via: [:regex, :semantic_cache, :classifier, :embedding, :llm_classifier]
  """
  @spec router(Macro.t()) :: Macro.t()
  defmacro router(opts) do
    opts = opts |> eval_opts(__CALLER__) |> Options.router()

    quote do
      @spectre_router Keyword.merge(@spectre_router, unquote(Macro.escape(opts)))
    end
  end

  @doc """
  Replaces the default evidence arbitrator.

  The arbitrator receives all candidate routes from the pipeline and decides
  whether to accept one, ask the LLM classifier, clarify, or fail.

      arbitrator MyApp.Router.Arbitrator, conflict: :llm
  """
  @spec arbitrator(Macro.t(), Macro.t()) :: Macro.t()
  defmacro arbitrator(module, opts \\ []) do
    module = Macro.expand(module, __CALLER__)
    opts = opts |> eval_opts(__CALLER__) |> Options.arbitration()

    quote do
      @spectre_router Keyword.put(
                        @spectre_router,
                        :arbitrator,
                        {unquote(module), unquote(Macro.escape(opts))}
                      )
    end
  end

  @doc """
  Configures the embedding adapter used by embedding-based router strategies.

      embedding MyApp.Embeddings, model: "text-embedding-3-small"
  """
  @spec embedding(Macro.t(), Macro.t()) :: Macro.t()
  defmacro embedding(module, opts \\ []) do
    module = Macro.expand(module, __CALLER__)
    opts = eval_opts(opts, __CALLER__)

    put_adapter(:embedding, module, opts)
  end

  @doc """
  Binds the intent example dataset used by routing and online collection.

  Dataset collection remains opt-in on each route with `collect_intent: true`.
  """
  @spec intent_dataset(Macro.t(), Macro.t()) :: Macro.t()
  defmacro intent_dataset(adapter, opts \\ []) do
    adapter = Macro.expand(adapter, __CALLER__)
    opts = eval_opts(opts, __CALLER__)

    quote do
      @spectre_router Keyword.merge(
                        @spectre_router,
                        Spectre.IntentDataset.normalize_options(
                          [intent_dataset: unquote(adapter)] ++ unquote(Macro.escape(opts))
                        )
                      )
    end
  end

  @doc """
  Attaches an action to a policy gate.

  Protection is action-centric rather than prompt-centric on purpose: the same
  dangerous action can be produced by DSL handlers or by an optional planner
  inspecting an LLM reply, and it must still pass the same policy.

      protect :delete_account, with: :delete_account_confirmation
  """
  @spec protect(Macro.t(), Macro.t()) :: Macro.t()
  defmacro protect(action_or_opts, opts \\ []) do
    protection = Actions.protection_from_ast(action_or_opts, opts, __CALLER__)

    quote do
      @spectre_protections unquote(Macro.escape(protection))
    end
  end

  @doc """
  Registers an action lifecycle hook.

  Hooks run after the action execution result is available, which makes them a
  good place for audit trails, delivery acknowledgements, and integration
  events that should not affect route selection.

      after_action :delete_account, on: :delivered, run: :audit_delete_account
  """
  @spec after_action(Macro.t(), Macro.t()) :: Macro.t()
  defmacro after_action(action, opts) do
    action = eval_value(action, __CALLER__)
    opts = eval_opts(opts, __CALLER__)
    hook = Actions.after_action_hook(action, opts)

    quote do
      @spectre_after_actions unquote(Macro.escape(hook))
    end
  end

  @doc """
  Registers a pre-execution guard for an action effect.

  Guards run right before the capability is invoked, after routing, planning,
  and any policy approval. A guard returning `:allow` lets execution proceed;
  `{:suppress, reply_text}` cancels the pending effect without invoking the
  capability and returns a normal reply result carrying that text. Use guards
  for host-state vetoes that no route or policy can see, such as "this user
  already has an open draft".

      before_action :create_project, run: {MyApp.Guards, :no_duplicate_draft}

  The guard receives `(action, ctx)` — also accepted as arity 1 (`action`) or
  a local agent function via an atom. `:all` matches every action.
  """
  @spec before_action(Macro.t(), Macro.t()) :: Macro.t()
  defmacro before_action(action, opts) do
    action = eval_value(action, __CALLER__)
    opts = eval_opts(opts, __CALLER__)
    guard = Actions.before_action_guard(action, opts)

    quote do
      @spectre_before_actions unquote(Macro.escape(guard))
    end
  end

  @doc """
  Declares route rules that belong to a conversation flow.

  Flow names are stored on routes and can be used by stateful applications to
  prioritize current-flow rules before general fallback rules.

      flow :projects do
        on :create, regex: ~r/create.*project/i
      end

  A Server-bound Agent dispatches this match with the key `{:projects, :create}`.
  Flows nest. A nested flow is a taxonomy grouping: each rule keeps the full
  path in `flow_path` while `flow` stays the innermost name. `inject`
  declarations and flow options are inherited by nested flows.

      flow :checkout do
        on :pay_card, semantic_examples: ["pay by card"]

        flow :shipping do
          on :track_parcel, semantic_examples: ["where is my parcel?"]
        end
      end

  The nested route dispatches as `{[:checkout, :shipping], :track_parcel}`.
  """
  @spec flow(Macro.t(), Macro.t()) :: Macro.t()
  defmacro flow(name, do: block) do
    Rules.flow(name, [], block, __CALLER__)
  end

  @doc """
  Declares a flow with extension-owned namespaced options.

  Mounted extensions consume their own options during the Agent's single
  compile pass. Unknown or unconsumed options fail compilation. Nested flows
  inherit the options of their ancestors; their own options win on conflict.
  """
  @spec flow(Macro.t(), Macro.t(), Macro.t()) :: Macro.t()
  defmacro flow(name, opts, do: block) do
    Rules.flow(name, eval_opts(opts, __CALLER__), block, __CALLER__)
  end

  @doc """
  Makes installed routes selectable by the Agent's router.

  Use `expose :documents` for an installation with one flow. Select individual
  scopes with `expose flows: [{:documents, :search}]` when an installation has
  several. Exposed route labels must be unique within the Agent.
  """
  @spec expose(Macro.t()) :: Macro.t()
  defmacro expose(declaration) do
    caller = __CALLER__

    if Module.get_attribute(caller.module, :spectre_kind) != :agent,
      do: raise(ArgumentError, "expose requires an Agent")

    exposures = declaration |> eval_value(caller) |> Rules.flow_exposures!()

    quote do
      @spectre_exposed_flows unquote(Macro.escape(exposures))
    end
  end

  @doc """
  Declares a global route that is checked before normal flow rules.

  Interrupts are useful for cancel, help, handoff, and other commands that
  should work regardless of the current flow.

      interrupt :cancel, regex: ~r/^cancel$/i do
        run :cancel_current
      end
  """
  @spec interrupt(Macro.t(), Macro.t(), Macro.t()) :: Macro.t()
  defmacro interrupt(label, opts, do: block) do
    Rules.interrupt(label, opts, block, __CALLER__)
  end

  @doc """
  Declares a global route using the compact keyword `do:` form.
  """
  @spec interrupt(Macro.t(), Macro.t()) :: Macro.t()
  defmacro interrupt(label, opts) when is_list(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "expected keyword options with do block")

    {block, opts} = Keyword.pop(opts, :do)
    Rules.interrupt(label, opts, block, __CALLER__)
  end

  defmacro interrupt(_label, other) do
    raise ArgumentError, "expected keyword options with do block, got: #{inspect(other)}"
  end

  @doc """
  Declares a policy gate for a pending action effect.

  A policy is a small deterministic router used only while an action effect is
  waiting for approval. It bypasses normal routing so a confirmation such as
  "yes" is interpreted as a policy response instead of a generic user intent.

      policy :delete_account_confirmation do
        request :confirm_delete_account
        accept :delete_confirmed, regex: ~r/^yes, delete$/i
        reject :delete_rejected, regex: ~r/^no$/i
        otherwise ask: :confirm_delete_account_retry
        attempts 3, then: :cancel_pending
      end
  """
  @spec policy(Macro.t(), Macro.t()) :: Macro.t()
  defmacro policy(name, do: block) do
    policy = Actions.parse_policy(name, block, __CALLER__)

    quote do
      @spectre_policies unquote(Macro.escape(policy))
    end
  end

  @spec put_adapter(atom(), Macro.t(), keyword()) :: Macro.t()
  defp put_adapter(key, module, opts) do
    quote do
      @spectre_config Keyword.put(
                        @spectre_config,
                        unquote(key),
                        {unquote(module), unquote(Macro.escape(opts))}
                      )
    end
  end

  @doc false
  @spec __before_compile__(Macro.Env.t()) :: Macro.t()
  defmacro __before_compile__(env), do: Compiler.compile(env.module)
end
