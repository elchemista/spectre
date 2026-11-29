defmodule Spectre.ServerPromptTest.Model do
  def complete(prompt, opts) do
    send(Keyword.fetch!(opts, :test_pid), {:server_model_prompt, prompt})
    {:ok, "generated answer"}
  end
end

defmodule Spectre.ServerPromptTest do
  use ExUnit.Case, async: true

  defp agent do
    module = Module.concat(__MODULE__, "Agent#{System.unique_integer([:positive])}")

    Code.compile_string("""
    defmodule #{inspect(module)} do
      use Spectre.Agent, server: MyApp.Server, prompt_root: "missing-agent-default-root"
      model Spectre.ServerPromptTest.Model
    end
    """)

    module
  end

  @tag :tmp_dir
  test "Server generation resolves templates from its own root", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "answer.text.heex"), "server-specific prompt")
    agent = agent()

    context = %{
      agent: agent,
      input: Spectre.Input.new("question"),
      assigns: %{},
      routing: %{},
      options: [prompt_root: dir],
      consumer: self()
    }

    request = %{
      input: context.input,
      prompt: :answer,
      assigns: %{},
      planning: false,
      stream: false
    }

    assert {:generated, %{text: "generated answer", proposals: []}} =
             Spectre.Server.Services.generate(request, context, test_pid: self())

    assert_receive {:server_model_prompt, prompt}
    assert prompt =~ "server-specific prompt"
  end

  @tag :tmp_dir
  test "Server root preserves prompt containment and rejects an invalid root", %{tmp_dir: dir} do
    agent = agent()
    ctx = %Spectre.Context{agent: agent, state: %Spectre.State{}}

    assert {:error, {:prompt_outside_root, _, _}} =
             Spectre.Prompt.resolve(agent, "../outside.text.heex", ctx, server_prompt_root: dir)

    assert {:error, {:invalid_server_prompt_root, false}} =
             Spectre.Prompt.resolve(agent, :answer, ctx, server_prompt_root: false)
  end

  test "bundled Server prompt roots resolve inside the application's priv directory" do
    agent = agent()
    ctx = %Spectre.Context{agent: agent, state: %Spectre.State{}}
    root = {:priv, :spectre, "templates/spectre.gen.agent"}

    assert {:ok, path} =
             Spectre.Prompt.resolve(agent, "server.ex.eex", ctx, server_prompt_root: root)

    assert String.ends_with?(path, "priv/templates/spectre.gen.agent/server.ex.eex")

    assert {:error, {:prompt_outside_root, _, _}} =
             Spectre.Prompt.resolve(agent, "mix.exs", ctx,
               server_prompt_root: {:priv, :spectre, ".."}
             )

    assert {:error, {:prompt_outside_root, _, _}} =
             Spectre.Prompt.resolve(agent, "../outside.text.heex", ctx, server_prompt_root: root)
  end

  @tag :tmp_dir
  test "mounted Activity keeps its root when a Server root is configured", %{tmp_dir: dir} do
    activity_mount_root = Path.join(dir, "activity_mount")
    server_root = Path.join(dir, "server")
    File.mkdir_p!(activity_mount_root)
    File.mkdir_p!(server_root)
    path = Path.join(activity_mount_root, "answer.text.heex")
    File.write!(path, "activity_mount prompt")
    File.write!(Path.join(server_root, "answer.text.heex"), "server prompt")
    activity_mount = Module.concat(__MODULE__, "Activity#{System.unique_integer([:positive])}")
    agent = Module.concat(__MODULE__, "MountedAgent#{System.unique_integer([:positive])}")

    Code.compile_string("""
    defmodule #{inspect(activity_mount)} do
      use Spectre.Activity, routes: true, prompt_root: #{inspect(activity_mount_root)}
      flow :billing do
        on :invoice
      end
    end
    defmodule #{inspect(agent)} do
      use Spectre.Agent, server: MyApp.Server
      activity #{inspect(activity_mount)}, as: :billing
    end
    """)

    ctx = %Spectre.Context{
      agent: agent,
      state: %Spectre.State{},
      route: %Spectre.Route{scope: {:activity_mount, :billing}}
    }

    assert {:ok, ^path} =
             Spectre.Prompt.resolve(agent, :answer, ctx, server_prompt_root: server_root)

    assert {:ok, "activity_mount prompt"} =
             Spectre.Prompt.render_asset(agent, :answer, ctx, server_prompt_root: server_root)

    context = %{
      agent: agent,
      input: Spectre.Input.new("question"),
      assigns: %{},
      routing: %{route: ctx.route},
      options: [prompt_root: server_root, runtime_scope: {:activity_mount, :billing}]
    }

    provider_ctx = Spectre.Server.ServiceContext.build(context, context.input, [], %{})

    assert {:ok, "server prompt"} =
             Spectre.Prompt.render_asset(agent, :answer, provider_ctx, provider_ctx.opts)

    assert {:error, {:prompt_outside_root, _, _}} =
             Spectre.Prompt.resolve(
               agent,
               "../outside.text.heex",
               provider_ctx,
               provider_ctx.opts
             )
  end
end
