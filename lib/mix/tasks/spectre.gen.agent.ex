defmodule Mix.Tasks.Spectre.Gen.Agent do
  @moduledoc """
  Generates an Agent, its Server callback module and a routing test.

      mix spectre.gen.agent MyApp.SupportAgent

  Files are never overwritten unless `--force` is passed. `--dry-run` performs
  validation and prints the complete plan without changing the filesystem.

  ## Options

    * `--dry-run` - print the files that would be generated;
    * `--force` - replace existing regular files.
    * `--server` - accepted for compatibility with existing generator commands.
  """

  use Mix.Task

  alias Mix.Tasks.Spectre.Gen.Support

  @shortdoc "Generate a Spectre Agent and test"
  @usage "expected: mix spectre.gen.agent MyApp.SupportAgent [--server] [--dry-run] [--force]"
  @server_templates [
    {"spectre.gen.agent/server_agent.ex.eex", "lib/<%= @module_path %>.ex"},
    {"spectre.gen.agent/server.ex.eex", "lib/<%= @server_path %>.ex"},
    {"spectre.gen.agent/server_agent_test.exs.eex", "test/<%= @module_path %>_test.exs"}
  ]

  @impl Mix.Task
  @doc false
  @spec run([String.t()]) :: :ok | no_return()
  def run(argv) do
    {opts, args, invalid} =
      OptionParser.parse(argv, strict: [server: :boolean, dry_run: :boolean, force: :boolean])

    if invalid != [], do: Mix.raise("invalid options\n\n#{@usage}")

    if opts[:server] == false, do: Mix.raise(@usage)

    module =
      case args do
        [name] -> name
        _ -> Mix.raise(@usage)
      end

    server =
      if String.ends_with?(module, "Agent"),
        do: String.replace_suffix(module, "Agent", "Server"),
        else: module <> "Server"

    server_path = server |> String.split(".") |> Enum.map_join("/", &Macro.underscore/1)
    argv = Enum.reject(argv, &(&1 in ["--server", "--no-server"]))
    Support.generate!(argv, @usage, @server_templates, server: server, server_path: server_path)
  end
end
