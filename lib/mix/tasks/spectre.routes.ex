defmodule Mix.Tasks.Spectre.Routes do
  @moduledoc """
  Displays an Agent's resolved routing destinations, including mounted Activities.

      mix spectre.routes MyApp.SupportAgent
      mix spectre.routes MyApp.SupportAgent --tree
      mix spectre.routes MyApp.SupportAgent --json

  Use `--tree` for flows, nested routes and their inherited entry policies.
  Use `--json` for machine-readable destinations including `entry_policy`.
  Both inspect compiled declarations without starting a Server. Entry policies
  are independent of confirmation for effects (`protected: true`).

  This reports declared destinations. Arbitrary Elixir guards in a Server's
  callbacks still require behavior tests; the task does not claim static
  coverage of every possible callback clause. A mounted Activity names its own
  Server when bound, or inherits the root Server otherwise.
  """
  use Mix.Task

  alias Spectre.Agent.EntryPolicy
  alias Spectre.Server.Router

  @shortdoc "Show Agent routes, flow trees, entry policies and Server destinations"

  @impl true
  @spec run([String.t()]) :: :ok | no_return()
  def run(argv) do
    {opts, args, invalid} = OptionParser.parse(argv, strict: [json: :boolean, tree: :boolean])

    if invalid != [] or length(args) != 1 or (opts[:tree] && opts[:json]),
      do: Mix.raise("expected: mix spectre.routes MyApp.Agent [--tree | --json]")

    Mix.Task.run("compile")
    agent = args |> hd() |> String.split(".") |> Module.concat()
    definition = Spectre.Definition.fetch!(agent)
    server = Keyword.get(definition.config, :server)

    catalog = EntryPolicy.catalog(agent)
    rules = Enum.map(Spectre.Definition.rules(agent), &Spectre.Rule.new/1)

    cond do
      opts[:tree] ->
        print_tree(agent, rules, catalog)

      opts[:json] ->
        routes = Enum.map(rules, &destination(&1, server, catalog))
        Mix.shell().info(Spectre.JSON.encode!(routes, pretty: true))

      true ->
        Mix.shell().info(
          "#{inspect(agent)} → #{if(server, do: inspect(server), else: "legacy runtime")}"
        )

        Enum.each(rules, &print_route(destination(&1, server, catalog)))
    end

    :ok
  end

  defp dispatch(rule),
    do: rule |> Spectre.Route.from_rule(:declared, nil) |> Router.dispatch_key()

  defp destination(rule, server, catalog) do
    key = dispatch(rule)

    %{
      intent: Atom.to_string(rule.label),
      flow_path: Enum.map(rule.flow_path, &Atom.to_string/1),
      scope: inspect(rule.scope),
      server: server_name(rule.owner, server),
      dispatch: inspect(key),
      handler: rule.handler |> elem(0) |> Atom.to_string(),
      entry_policy: Atom.to_string(EntryPolicy.route(catalog, key)),
      protected: Keyword.get(rule.opts, :protected, false)
    }
  end

  defp print_tree(agent, [], _catalog), do: Mix.shell().info("#{inspect(agent)}\n  (no routes)")

  defp print_tree(agent, rules, catalog) do
    paths = Enum.with_index(rules, &path(&1, &2, catalog))
    rows = branches(paths, " ")
    width = rows |> Enum.map(fn {name, _} -> String.length(name) end) |> Enum.max()

    lines =
      Enum.map(rows, fn {name, policy} ->
        String.pad_trailing(name, width + 2) <> to_string(policy)
      end)

    Mix.shell().info(Enum.join([inspect(agent) | lines], "\n"))
  end

  defp path(rule, index, catalog) do
    scope = rule.scope
    default = EntryPolicy.flow(catalog, scope, [])

    mount =
      case scope do
        :agent -> []
        {:activity_mount, id} -> [{scope, "Activity #{inspect(id)}", default}]
      end

    flows =
      case rule.flow_path do
        [] ->
          [{:global, "(global)", default}]

        path ->
          path
          |> Enum.scan([], fn name, parent -> parent ++ [name] end)
          |> Enum.map(fn prefix ->
            {:flow, to_string(List.last(prefix)), EntryPolicy.flow(catalog, scope, prefix)}
          end)
      end

    # A leaf is a declaration, even if its label matches a sibling or a flow.
    leaf = {index, to_string(rule.label), EntryPolicy.route(catalog, dispatch(rule))}
    mount ++ flows ++ [leaf]
  end

  defp branches([], _indent), do: []

  defp branches(paths, indent) do
    children = Enum.group_by(paths, &hd/1, &tl/1)
    nodes = paths |> Enum.map(&hd/1) |> Enum.uniq()
    last = List.last(nodes)

    Enum.flat_map(nodes, fn {_, name, policy} = node ->
      {joint, padding} = if node == last, do: {"└── ", "    "}, else: {"├── ", "│   "}
      tails = Enum.reject(children[node], &(&1 == []))
      [{indent <> joint <> name, policy} | branches(tails, indent <> padding)]
    end)
  end

  @spec server_name(module() | nil, module() | nil) :: String.t() | nil
  defp server_name(owner, fallback) do
    server =
      if Code.ensure_loaded?(owner) and function_exported?(owner, :__spectre_server__, 0),
        do: owner.__spectre_server__() || fallback,
        else: fallback

    if server, do: inspect(server)
  end

  defp print_route(route) do
    flow = if route.flow_path == [], do: "(global)", else: Enum.join(route.flow_path, "/")
    destination = if route.handler == "server", do: "handle_flow/3", else: route.handler

    Mix.shell().info(
      "#{route.scope} #{flow} #{route.intent} → #{destination} #{route.dispatch} protected=#{route.protected}"
    )
  end
end
