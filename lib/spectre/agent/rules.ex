defmodule Spectre.Agent.Rules do
  @moduledoc false

  import Spectre.Agent.AST, only: [calls: 1, eval_opts: 2, eval_value: 2]

  alias Spectre.Agent.{Actions, EntryPolicy, Options}
  alias Spectre.Definition
  alias Spectre.Extension
  alias Spectre.Flow.Port
  alias Spectre.Prompt.Operation
  alias Spectre.Router.Adapter.Compiler, as: RouterAdapterCompiler
  alias Spectre.Stack.Binding
  alias Spectre.Stack.Value, as: StackValue

  @consumed_rule_option_keys [
    :regex,
    :bag,
    :jaro,
    :embedding,
    :train,
    :training,
    :cache,
    :learn,
    :check,
    :checks,
    :via,
    :semantic_examples,
    :collect_intent,
    :match_with
  ]

  @spec compile_router!(module()) :: keyword()
  def compile_router!(module) do
    router = Module.get_attribute(module, :spectre_router) || []

    RouterAdapterCompiler.compile_router!(module, router, [
      :entry_policy | @consumed_rule_option_keys
    ])
  end

  @spec flow_exposures!(term()) :: [{term(), :only | {:scope, atom()}}]
  def flow_exposures!(flows: flows) when is_list(flows) do
    Enum.map(flows, fn
      {id, scope} when is_atom(scope) and scope not in [nil, true, false] ->
        {installation_id!(id), {:scope, scope}}

      invalid ->
        raise ArgumentError, "invalid exposed flow #{inspect(invalid)}"
    end)
  end

  def flow_exposures!(id), do: [{installation_id!(id), :only}]

  defp installation_id!(id) do
    if StackValue.valid_id?(id) and id not in [true, false],
      do: id,
      else: raise(ArgumentError, "invalid exposed flow installation #{inspect(id)}")
  end

  @spec compile_exposed_rules!(list(), module() | nil) :: [map()]
  def compile_exposed_rules!(exposures, stack) do
    for {id, scope, binding} <- Binding.compile_flows!(stack, exposures),
        declaration <- binding.routes do
      {label, opts} = Port.rule_options!(declaration)
      opts = Options.rule(opts)
      path = [scope]
      handler = {:server, {path, label}, [flow_port: {id, scope, binding.module}]}

      label
      |> rule_data(path, opts, handler, false)
      |> RouterAdapterCompiler.preflight_rule_data!(:agent)
    end
  end

  @spec flow(atom(), keyword(), Macro.t(), Macro.Env.t()) :: Macro.t()
  def flow(name, opts, block, caller) do
    if length(Keyword.get_values(opts, :navigation)) > 1,
      do: raise(ArgumentError, "duplicate navigation option")

    declaration = {name, Keyword.fetch(opts, :navigation)}
    rules = parse_flow_rules([name], Keyword.delete(opts, :navigation), block, caller, [], [])

    quote do
      @spectre_navigation unquote(Macro.escape(declaration))

      unquote(Macro.escape(rules))
      |> Enum.each(&Module.put_attribute(__MODULE__, :spectre_rules, &1))
    end
  end

  @spec interrupt(atom(), Macro.t(), Macro.t(), Macro.Env.t()) :: Macro.t()
  def interrupt(label, opts, block, caller) do
    rule = build_rule(label, [], eval_opts(opts, caller), block, caller, true)

    quote do
      @spectre_rules unquote(Macro.escape(rule))
    end
  end

  @spec parse_flow_rules(
          [atom()],
          keyword(),
          Macro.t(),
          Macro.Env.t(),
          [Operation.t()],
          keyword()
        ) ::
          [map()]
  defp parse_flow_rules(
         path,
         flow_opts,
         block,
         caller,
         inherited_injections,
         inherited_defaults
       ) do
    if Keyword.has_key?(flow_opts, :navigation),
      do: raise(ArgumentError, "navigation is supported only on top-level flows")

    flow_opts = EntryPolicy.flow_options!(caller.module, path, flow_opts)
    {local_defaults, flow_opts} = Keyword.pop(flow_opts, :defaults, [])
    defaults = Keyword.merge(inherited_defaults, local_defaults)

    {injection_calls, rule_calls} =
      block
      |> calls()
      |> Enum.split_with(&injection_call?/1)

    injections =
      inherited_injections ++ Enum.map(injection_calls, &parse_flow_injection(&1, caller, path))

    Enum.flat_map(rule_calls, fn
      {:on, _meta, [label]} ->
        [flow_rule(label, path, [], nil, caller, injections, flow_opts, defaults)]

      {:on, _meta, [label, opts]} when is_list(opts) ->
        {block, opts} = Keyword.pop(opts, :do)
        [flow_rule(label, path, opts, block, caller, injections, flow_opts, defaults)]

      {:on, _meta, [label, opts, [do: block]]} ->
        [flow_rule(label, path, opts, block, caller, injections, flow_opts, defaults)]

      {:flow, _meta, [name, opts]} when is_atom(name) ->
        {opts, nested_block} = split_do!(opts)
        nested_opts = Keyword.merge(flow_opts, eval_opts(opts, caller))
        parse_flow_rules(path ++ [name], nested_opts, nested_block, caller, injections, defaults)

      {:flow, _meta, [name, opts, [do: nested_block]]} when is_atom(name) ->
        nested_opts = Keyword.merge(flow_opts, eval_opts(opts, caller))
        parse_flow_rules(path ++ [name], nested_opts, nested_block, caller, injections, defaults)

      other ->
        raise ArgumentError, "invalid flow declaration: #{Macro.to_string(other)}"
    end)
  end

  @spec flow_rule(
          atom(),
          [atom()],
          Macro.t(),
          Macro.t(),
          Macro.Env.t(),
          [Operation.t()],
          keyword(),
          keyword()
        ) ::
          map()
  defp flow_rule(label, path, opts, block, caller, injections, flow_opts, defaults) do
    opts = Keyword.merge(defaults, eval_opts(opts, caller))

    label
    |> build_rule(path, opts, block, caller, false)
    |> Map.put(:injections, injections)
    |> Map.put(:flow_opts, flow_opts)
  end

  @spec injection_call?(Macro.t()) :: boolean()
  defp injection_call?({:inject, _meta, _args}), do: true
  defp injection_call?(_call), do: false

  @spec parse_flow_injection(Macro.t(), Macro.Env.t(), [atom()]) :: Operation.t()
  defp parse_flow_injection({:inject, meta, [id]}, caller, path) do
    operation_opts = [source_line: Keyword.get(meta, :line, caller.line)]
    Operation.new(Macro.expand(id, caller), operation_opts, {:flow_path, path})
  end

  defp parse_flow_injection({:inject, meta, [id, opts]}, caller, path) do
    operation_opts =
      opts
      |> eval_opts(caller)
      |> Keyword.put_new(:source_line, Keyword.get(meta, :line, caller.line))

    Operation.new(Macro.expand(id, caller), operation_opts, {:flow_path, path})
  end

  @spec split_do!(term()) :: {keyword(), Macro.t()} | no_return()
  defp split_do!(opts_ast) when is_list(opts_ast) do
    {block, opts} = Keyword.pop(opts_ast, :do)

    if is_nil(block) do
      raise ArgumentError, "expected do block"
    end

    {opts, block}
  end

  defp split_do!(other),
    do: raise(ArgumentError, "expected keyword options with do block, got: #{inspect(other)}")

  defp build_rule(label, flow_path, opts, block, caller, global?) do
    opts = Options.rule(opts)
    handler = route_handler(block, flow_path, label, caller)

    label
    |> rule_data(flow_path, opts, handler, global?)
    |> RouterAdapterCompiler.preflight_rule_data!(definition_scope(caller.module))
  end

  defp rule_data(label, flow_path, opts, handler, global?) do
    %{
      label: label,
      flow: List.last(flow_path),
      flow_path: flow_path,
      handler: handler,
      regex: List.wrap(Keyword.get(opts, :regex, [])),
      bag: examples_from_opts(opts, :bag),
      jaro: examples_from_opts(opts, :jaro),
      embedding: examples_from_opts(opts, :embedding),
      cache: cache_enabled?(opts),
      learn: Keyword.get(opts, :learn, false),
      checks: rule_checks(opts),
      via: route_via(opts),
      global?: global?,
      injections: [],
      opts: Keyword.drop(opts, @consumed_rule_option_keys)
    }
  end

  defp route_handler(nil, path, label, caller) do
    config = Module.get_attribute(caller.module, :spectre_config) || []
    kind = Module.get_attribute(caller.module, :spectre_kind)
    server = Keyword.get(config, :server)

    if server != nil and (not is_atom(server) or server in [true, false]) do
      raise ArgumentError, "invalid_server: #{inspect(server)}"
    end

    if server || kind == :activity_mount do
      {:server, {path, label}, []}
    else
      raise ArgumentError,
            "expected do block; bodyless on declarations require an Agent server: binding"
    end
  end

  defp route_handler(block, _path, _label, caller) do
    if (Module.get_attribute(caller.module, :spectre_config) || [])[:server] do
      raise ArgumentError,
            "declare the route without a body and implement handle_flow/3 in its Server"
    end

    parse_handler(block, caller)
  end

  @spec definition_scope(module()) :: Definition.scope()
  defp definition_scope(module) do
    case Module.get_attribute(module, :spectre_kind) do
      :activity_mount -> {:activity_mount, Module.get_attribute(module, :spectre_definition_id)}
      _agent -> :agent
    end
  end

  @spec examples_from_opts(keyword(), atom()) :: [term()]
  defp examples_from_opts(opts, key) do
    opts
    |> Keyword.get(key, [])
    |> case do
      examples when is_list(examples) ->
        Keyword.get(examples, :examples, examples)

      example ->
        List.wrap(example)
    end
    |> Enum.reject(&is_nil/1)
  end

  @spec parse_handler(Macro.t(), Macro.Env.t()) :: Spectre.Rule.handler()
  defp parse_handler({kind, _meta, [argument]}, _caller)
       when kind in [:ask, :reason, :act, :run, :reply],
       do: {kind, argument, []}

  defp parse_handler({kind, _meta, [argument, opts]}, caller)
       when kind in [:ask, :reason, :act, :run, :reply],
       do: {kind, argument, eval_opts(opts, caller)}

  defp parse_handler({:action, _meta, [action]}, caller),
    do: {:action, eval_value(action, caller), []}

  defp parse_handler({:action, _meta, [action, [do: block]]}, caller) do
    action = eval_value(action, caller)
    {:action, action, Actions.parse_action_block(action, block, caller)}
  end

  defp parse_handler({:action, _meta, [action, opts, [do: block]]}, caller) do
    action = eval_value(action, caller)

    opts =
      opts
      |> eval_opts(caller)
      |> Keyword.merge(Actions.parse_action_block(action, block, caller))

    {:action, action, opts}
  end

  defp parse_handler({:action, _meta, [action, opts]}, caller),
    do: {:action, eval_value(action, caller), eval_opts(opts, caller)}

  defp parse_handler({:call_operation, _meta, [operation]}, caller),
    do: {:operation, eval_value(operation, caller), []}

  defp parse_handler({:call_operation, _meta, [operation, opts]}, caller),
    do: {:operation, eval_value(operation, caller), eval_opts(opts, caller)}

  defp parse_handler({:__block__, _meta, [one]}, caller), do: parse_handler(one, caller)

  defp parse_handler(other, caller) do
    case Extension.expand_handler(caller.module, other, caller) do
      {:ok, expanded} when expanded != other ->
        parse_handler(expanded, caller)

      {:ok, ^other} ->
        raise ArgumentError,
              "Spectre extension returned the unchanged handler: #{Macro.to_string(other)}"

      :ignore ->
        case Macro.expand_once(other, caller) do
          ^other ->
            raise ArgumentError,
                  "expected ask/run/reply/action handler, call_operation, or reason/act handler, got: #{Macro.to_string(other)}"

          expanded ->
            parse_handler(expanded, caller)
        end
    end
  end

  @spec cache_enabled?(keyword()) :: boolean()
  defp cache_enabled?(opts) do
    case Keyword.get(opts, :cache, true) do
      value when value in [true, false] ->
        value

      value ->
        raise ArgumentError, "cache: accepts only true or false, got: #{inspect(value)}"
    end
  end

  @spec route_via(keyword()) :: [atom()]
  defp route_via(opts) do
    List.wrap(Keyword.get(opts, :via, []))
  end

  @spec rule_checks(keyword()) :: [term()]
  defp rule_checks(opts) do
    []
    |> Kernel.++(List.wrap(Keyword.get(opts, :check, [])))
    |> Kernel.++(List.wrap(Keyword.get(opts, :checks, [])))
  end
end
