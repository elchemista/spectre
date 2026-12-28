defmodule Spectre.Agent.EntryPolicy do
  @moduledoc false

  alias Spectre.Definition
  alias Spectre.Server.Router

  @policies [:free, :governed, :confirm]

  def validate!(opts) do
    case Keyword.get_values(opts, :entry_policy) do
      [] -> :ok
      [policy] when policy in @policies -> :ok
      _ -> raise ArgumentError, "entry_policy expects one of :free, :governed or :confirm"
    end
  end

  def flow_options!(module, path, opts) do
    validate!(opts)

    if policy = opts[:entry_policy],
      do: Module.put_attribute(module, :spectre_flow_entries, {path, policy})

    Keyword.delete(opts, :entry_policy)
  end

  def compile!(module, config, rules) do
    validate!(config)
    flows = Module.get_attribute(module, :spectre_flow_entries)

    if Keyword.has_key?(config, :flow_entry_policies),
      do: raise(ArgumentError, "declare entry_policy on individual flows")

    if (flows != [] or Keyword.has_key?(config, :entry_policy) or
          Enum.any?(rules, &Keyword.has_key?(&1.opts, :entry_policy))) and
         is_nil(config[:server]) and Module.get_attribute(module, :spectre_kind) == :agent,
       do: raise(ArgumentError, "entry_policy requires an Agent with a Server")

    if flows == [], do: config, else: Keyword.put(config, :flow_entry_policies, unique!(flows))
  end

  defp unique!(entries) do
    Enum.reduce(entries, %{}, fn {key, policy}, acc ->
      case acc do
        %{^key => other} when other != policy ->
          raise ArgumentError, "conflicting entry_policy for #{inspect(key)}"

        _ ->
          Map.put(acc, key, policy)
      end
    end)
  end

  # Use compiled dispatch keys, including the complete path and mount. A router
  # result supplies a selection, never an override of the configured policy.
  @free %{scopes: %{agent: %{default: :free, flows: %{}}}, routes: %{}, modes: []}

  def catalog(agent) do
    if Code.ensure_loaded?(agent) and function_exported?(agent, :__spectre_entry_policies__, 0),
      do: agent.__spectre_entry_policies__(),
      else: @free
  end

  def build(definition) do
    root = scope(definition, :free)

    mounted =
      for mount <- definition.activity_mounts do
        child = Definition.fetch!(mount.module)
        {{:activity_mount, mount.id}, scope(child, root.default), child.rules}
      end

    sources = [{:agent, root, definition.rules} | mounted]

    if Enum.any?(sources, &configured?/1) do
      routes =
        for {id, scope, rules} <- sources, raw <- rules do
          rule = Spectre.Rule.new(Map.put(raw, :scope, id))
          key = rule |> Spectre.Route.from_rule(:declared, nil) |> Router.dispatch_key()
          {key, Keyword.get(rule.opts, :entry_policy, inherited(scope, rule.flow_path))}
        end

      scopes = Map.new(sources, fn {id, scope, _} -> {id, scope} end)
      defaults = Enum.flat_map(scopes, fn {_, s} -> [s.default | Map.values(s.flows)] end)
      policies = defaults ++ Enum.map(routes, &elem(&1, 1))
      modes = Enum.filter([:governed, :confirm], &(&1 in policies))
      %{scopes: scopes, routes: unique!(routes), modes: modes}
    else
      @free
    end
  end

  defp configured?({_, scope, rules}) do
    scope.default != :free or map_size(scope.flows) > 0 or
      Enum.any?(rules, &Keyword.has_key?(&1.opts, :entry_policy))
  end

  defp scope(definition, parent) do
    %{
      default: Keyword.get(definition.config, :entry_policy, parent),
      flows: Keyword.get(definition.config, :flow_entry_policies, %{})
    }
  end

  def flow(%{modes: []}, _scope, _path), do: :free
  def flow(catalog, scope, path), do: inherited(Map.fetch!(catalog.scopes, scope), path)

  defp inherited(scope, []), do: scope.default

  defp inherited(scope, path),
    do: Map.get_lazy(scope.flows, path, fn -> inherited(scope, Enum.drop(path, -1)) end)

  def route(%{modes: []}, _key), do: :free
  def route(catalog, key), do: Map.get(catalog.routes, key, :undeclared)
end
