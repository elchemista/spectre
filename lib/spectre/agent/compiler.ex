defmodule Spectre.Agent.Compiler do
  @moduledoc false

  alias Spectre.Agent.{Options, Rules}
  alias Spectre.Definition
  alias Spectre.Definition.Validator
  alias Spectre.Extension
  alias Spectre.Stack.Binding

  @spec setup!(module(), keyword()) :: :ok
  def setup!(module, opts) do
    kind = Keyword.get(opts, :__spectre_kind__, :agent)
    id = Keyword.get(opts, :id, module)
    version = Keyword.get(opts, :version, 1)
    config = Options.default_config(opts, kind)
    router = Options.default_router(opts, kind)

    if kind == :activity_mount and Keyword.has_key?(opts, :arbitrator) do
      raise ArgumentError,
            "Mounted Activities inherit the Agent router and cannot configure :arbitrator"
    end

    setup_module!(module, config, router, kind, id, version)
  end

  @spec setup_module!(module(), keyword(), keyword(), atom(), term(), pos_integer()) :: :ok
  defp setup_module!(module, config, router, kind, definition_id, definition_version) do
    # Register eagerly while `use Spectre.Agent` expands. Stack extensions are
    # then visible to Flow handler parsing in the same module, while Agent
    # remains the only owner of the eventual before-compile pass.
    Module.register_attribute(module, :spectre_config, persist: false)
    Module.register_attribute(module, :spectre_named_classifiers, persist: false)
    Module.register_attribute(module, :spectre_rules, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_exposed_flows, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_policies, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_after_actions, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_before_actions, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_protections, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_router, persist: false)
    Module.register_attribute(module, :spectre_injections, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_activity_mounts, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_requirements, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_extensions, accumulate: true, persist: false)
    Module.register_attribute(module, :spectre_stack_refs, persist: false)
    Module.register_attribute(module, :spectre_kind, persist: false)
    Module.register_attribute(module, :spectre_definition_id, persist: false)
    Module.register_attribute(module, :spectre_definition_version, persist: false)

    Module.put_attribute(module, :spectre_config, config)
    Module.put_attribute(module, :spectre_router, router)
    Module.put_attribute(module, :spectre_kind, kind)
    Module.put_attribute(module, :spectre_definition_id, definition_id)
    Module.put_attribute(module, :spectre_definition_version, definition_version)

    if kind == :agent do
      Binding.setup_agent!(module, Keyword.get(config, :stack))
    else
      Module.put_attribute(module, :spectre_stack_refs, [])
    end

    :ok
  end

  @spec compile(module()) :: Macro.t()
  # DSL callback generation necessarily contains several definition clauses.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def compile(module) do
    metadata = compile_metadata(module)
    definition = compile_definition(module, metadata)

    quote do
      @doc false
      def __spectre_definition__, do: unquote(Macro.escape(definition))

      @doc false
      def __spectre_config__, do: unquote(Macro.escape(metadata.config))

      @doc false
      def __spectre_server__, do: unquote(Keyword.get(metadata.config, :server))

      @doc false
      def __spectre_router__, do: unquote(Macro.escape(metadata.router))

      @doc false
      def __spectre_rules__, do: unquote(Macro.escape(metadata.rules))

      @doc false
      def __spectre_policies__, do: unquote(Macro.escape(metadata.policies))

      @doc false
      def __spectre_protections__, do: unquote(Macro.escape(metadata.protections))

      @doc false
      def __spectre_after_actions__, do: unquote(Macro.escape(metadata.after_actions))

      @doc false
      def __spectre_before_actions__, do: unquote(Macro.escape(metadata.before_actions))

      @doc false
      def __spectre_injections__, do: unquote(Macro.escape(metadata.injections))

      @doc false
      def __spectre_activity_mounts__, do: unquote(Macro.escape(metadata.activity_mounts))

      @doc false
      def __spectre_requirements__, do: unquote(Macro.escape(metadata.requirements))

      @doc false
      def __spectre_extensions__, do: unquote(Macro.escape(metadata.extensions))

      @doc false
      def __spectre_stack_refs__, do: unquote(Macro.escape(metadata.stack_refs))

      @doc false
      def __spectre_prompt_root__ do
        Keyword.get(__spectre_config__(), :prompt_root, "priv/spectre/prompts")
      end
    end
  end

  @spec compile_metadata(module()) :: map()
  defp compile_metadata(module) do
    extensions =
      module
      |> Module.get_attribute(:spectre_extensions)
      |> reverse_attribute()
      |> then(&Extension.compile_all!(module, &1))

    base_config = Module.get_attribute(module, :spectre_config) || []

    local_rules =
      module
      |> Module.get_attribute(:spectre_rules)
      |> Enum.reverse()
      |> Enum.map(&compile_rule_constraints!(&1, extensions))

    exposures =
      module
      |> Module.get_attribute(:spectre_exposed_flows)
      |> reverse_attribute()
      |> Enum.concat()

    rules = local_rules ++ Rules.compile_exposed_rules!(exposures, base_config[:stack])
    extension_defaults = Extension.merge_agent_config([], extensions)

    config =
      extension_defaults |> Keyword.merge(base_config) |> Binding.compile_services!(extensions)

    config =
      if Module.get_attribute(module, :spectre_named_classifiers) do
        classifier =
          Keyword.merge(
            Keyword.get(extension_defaults, :classifier, []),
            Keyword.get(base_config, :classifier, [])
          )

        Keyword.put(config, :classifier, classifier)
      else
        config
      end

    router = Rules.compile_router!(module)

    %{
      config: config,
      router: router,
      rules: rules,
      policies: module |> Module.get_attribute(:spectre_policies) |> policy_map(),
      after_actions:
        module |> Module.get_attribute(:spectre_after_actions) |> reverse_attribute(),
      before_actions:
        module |> Module.get_attribute(:spectre_before_actions) |> reverse_attribute(),
      protections: module |> Module.get_attribute(:spectre_protections) |> reverse_attribute(),
      injections: module |> Module.get_attribute(:spectre_injections) |> reverse_attribute(),
      activity_mounts:
        module |> Module.get_attribute(:spectre_activity_mounts) |> reverse_attribute(),
      requirements: module |> Module.get_attribute(:spectre_requirements) |> reverse_attribute(),
      extensions: extensions,
      stack_refs: Module.get_attribute(module, :spectre_stack_refs) || [],
      kind: Module.get_attribute(module, :spectre_kind) || :agent,
      id: Module.get_attribute(module, :spectre_definition_id) || module,
      version: Module.get_attribute(module, :spectre_definition_version) || 1
    }
  end

  @spec compile_definition(module(), map()) :: Definition.t()
  defp compile_definition(module, metadata) do
    %{
      kind: metadata.kind,
      id: metadata.id,
      version: metadata.version,
      owner: module,
      prompt_root: Keyword.get(metadata.config, :prompt_root, "priv/spectre/prompts"),
      config: metadata.config,
      router: metadata.router,
      rules: metadata.rules,
      policies: metadata.policies,
      protections: metadata.protections,
      after_actions: metadata.after_actions,
      before_actions: metadata.before_actions,
      injections: metadata.injections,
      requirements: metadata.requirements,
      activity_mounts: metadata.activity_mounts,
      extensions: metadata.extensions,
      stack_refs: metadata.stack_refs,
      stack: Keyword.get(metadata.config, :stack)
    }
    |> Definition.new()
    |> Validator.validate!()
  end

  @spec policy_map([map()] | nil) :: map()
  defp policy_map(nil), do: %{}

  defp policy_map(policies) do
    policies = Enum.reverse(policies)
    names = Enum.map(policies, & &1.name)

    case names -- Enum.uniq(names) do
      [] -> Map.new(policies, fn policy -> {policy.name, policy} end)
      [duplicate | _rest] -> raise ArgumentError, "duplicate policy #{inspect(duplicate)}"
    end
  end

  @spec compile_rule_constraints!(map(), [Spectre.Extension.Mount.t()]) :: map()
  defp compile_rule_constraints!(rule, extensions) do
    {constraints, remaining} =
      rule
      |> Map.get(:flow_opts, [])
      |> Extension.flow_constraints(extensions)

    case remaining do
      [] ->
        rule
        |> Map.delete(:flow_opts)
        |> Map.put(:constraints, constraints)

      unknown ->
        raise ArgumentError,
              "unknown flow options for #{inspect(rule.flow)}: #{inspect(Keyword.keys(unknown))}"
    end
  end

  @spec reverse_attribute(list() | nil) :: list()
  defp reverse_attribute(nil), do: []
  defp reverse_attribute(values), do: Enum.reverse(values)
end
