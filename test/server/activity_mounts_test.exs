defmodule Spectre.Server.ActivityMountsTest do
  use ExUnit.Case, async: true
  alias Spectre.Inference.ProviderEvent
  alias Spectre.Server
  alias Spectre.Server.Activities
  alias Spectre.Server.PreRoute

  defmodule ActivityServer do
    use Spectre.Server

    def init(_, ctx) do
      send(ctx.identity.observer, {:activity_mount_started, ctx.activity_mount.id, self()})
      {:ok, assign(ctx, :count, 0)}
    end

    def handle_flow({:work, :run}, input, ctx) do
      send(
        ctx.identity.observer,
        {:activity_mount_flow, ctx.activity_mount.id, self(), ctx.routing.route.scope}
      )

      generate(assign(ctx, :count, ctx.assigns.count + 1), input.text, on_result: :done)
    end

    def handle_flow(:unmatched, _, ctx), do: respond(ctx, "activity_mount unmatched")
    def handle_result(:done, {:generated, %{text: text}}, ctx), do: respond(ctx, text)
    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
    def handle_call(:context, _, ctx), do: {:reply, ctx, ctx}

    def handle_call(:block, _, ctx) do
      send(ctx.identity.observer, {:blocked, self()})
      receive do: (:release -> :ok)
      {:reply, :ok, ctx}
    end

    def handle_cast(:tick, ctx), do: {:noreply, assign(ctx, :ticks, 1)}
    def handle_info(:tick, ctx), do: {:noreply, assign(ctx, :ticks, 2)}
  end

  defmodule Work do
    use Spectre.Activity, id: :work, server: ActivityServer

    flow :work do
      on(:run, regex: ~r/^work/)
    end
  end

  defmodule Other do
    use Spectre.Activity, id: :other, server: ActivityServer

    flow :work do
      on(:run, regex: ~r/^other/)
    end
  end

  defmodule RootServer do
    use Spectre.Server
    def handle_flow({:root, :ping}, _, ctx), do: respond(ctx, "pong")

    def handle_flow({:root, :bad_delegate}, _, ctx),
      do: delegate(ctx, :work, %{text: "work", meta: %{nonportable: self()}})

    def handle_flow({:root, :delegate}, _, ctx), do: delegate(ctx, :work, "work delegated")

    def handle_result(:delegate, result, ctx) do
      send(ctx.identity.observer, {:delegation, result})
      no_response(ctx)
    end

    def handle_result(tag, result, ctx), do: super(tag, result, ctx)

    def handle_info(message, ctx) do
      send(ctx.identity.observer, {:application_message, message})
      {:noreply, ctx}
    end

    def handle_activity(%{key: activity_mount}, {:output, event}, ctx) do
      send(ctx.identity.observer, {:activity_mount_event, activity_mount, event})
      no_response(ctx)
    end

    def handle_activity(_, _, ctx), do: ctx
  end

  defmodule Root do
    use Spectre.Agent, server: RootServer
    router(strategies: [:regex])

    flow :root do
      on(:ping, regex: ~r/^ping$/)
      on(:bad_delegate, regex: ~r/^bad delegate$/)
      on(:delegate, regex: ~r/^delegate$/)
    end

    activity(Work, as: :work)
    activity(Other, as: :other)
  end

  defmodule ManualServer do
    use Spectre.Server

    def handle_flow({:root, :retry}, input, ctx) do
      ["retry", ref] = String.split(input.text, " ", parts: 2)
      Spectre.Server.restart_activity(ctx, ref)
    end
  end

  defmodule ManualWorker do
    use Spectre.Server

    def handle_call(:ask, _, ctx),
      do: {:reply, :ok, await_input(ctx, :answer, prompt: "Which report?", timeout: :infinity)}

    def handle_call({:report, value}, _, ctx),
      do: {:reply, :ok, Spectre.Server.message_parent(ctx, value)}

    def handle_result(:answer, {:ok, %Spectre.Input{text: text}}, ctx),
      do: Spectre.Server.message_parent(ctx, {:answer, text})

    def handle_signal(:ping, ctx), do: Spectre.Server.message_parent(ctx, :pong)
  end

  defmodule ManualRoutes do
    use Spectre.Activity, server: ManualWorker
  end

  defmodule ManualAgent do
    use Spectre.Agent, server: ManualServer
    router(strategies: [:regex])
    activity(ManualRoutes, as: :work, restart: :temporary)
    activity(ManualRoutes, as: :reporter)

    flow :root do
      on(:retry, regex: ~r/^retry /)
    end
  end

  test "a manually supervised mount reports a crash and can be restarted by its parent" do
    root = start_supervised!({Spectre.Server, agent: ManualAgent, consumer: self()})

    assert_receive {Spectre.Server, ^root, {:activity, %{ref: first, key: :work}, :started}},
                   3_000

    {:ok, pid} = Spectre.Server.activity_server(root, :work)
    Process.exit(pid, :kill)

    assert_receive {Spectre.Server, ^root,
                    {:activity, %{ref: ^first, restartable: true}, {:failed, :killed}}},
                   3_000

    assert {:ok, _} = Spectre.Server.input(root, "retry #{first}")

    assert_receive {Spectre.Server, ^root,
                    {:activity, %{ref: second, retry_of: ^first, key: :work}, :started}},
                   3_000

    assert first != second
    {:ok, fresh} = Spectre.Server.activity_server(root, :work)
    assert fresh != pid
  end

  test "recovering the root respects a manual mount's pending restart decision" do
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    opts = [subject: Spectre.Identity.uuid7(), consumer: self()]
    {:ok, root} = Spectre.Supervisor.summon(supervisor, ManualAgent, opts)
    assert_receive {Server, ^root, {:activity, %{ref: ref, key: :work}, :started}}, 3_000
    {:ok, child} = Server.activity_server(root, :work)
    Process.exit(child, :kill)
    assert_receive {Server, ^root, {:activity, %{ref: ^ref}, {:failed, :killed}}}, 3_000
    Process.exit(root, :kill)

    assert_receive {Server, replacement, {:activity, %{key: :reporter}, :started}}
                   when replacement != root,
                   3_000

    root = replacement
    assert {:error, _} = Server.activity_server(root, :work)
    assert {:ok, %{status: :failed}} = Server.activity(root, ref)
    assert {:ok, _} = Server.input(root, "retry #{ref}")
    assert_receive {Server, ^root, {:activity, %{key: :work, retry_of: ^ref}, :started}}, 3_000
  end

  test "a mounted process keeps its identity and two-way messages after coordinator loss" do
    root = start_supervised!({Server, agent: ManualAgent, consumer: self()})
    assert_receive {Server, ^root, {:activity, %{key: :work, ref: ref}, :started}}, 3_000
    {:ok, worker} = Server.activity_server(root, :work)
    :ok = GenServer.call(worker, :ask)

    assert_receive {Server, ^root,
                    {:activity, %{ref: ^ref}, {:waiting_input, %{id: id, revision: revision}}}},
                   3_000

    {coordinator, _token} = :sys.get_state(root).activity_connection
    Process.exit(coordinator, :kill)
    assert_receive {Server, ^root, {:activities_unavailable, :coordinator_stopped}}, 3_000

    assert {:ok, ^worker} = Server.activity_server(root, :work)
    assert {:ok, %{ref: ^ref, status: :running}} = Server.activity(root, :work)
    assert {:ok, _} = Server.input(root, "November", activity: ref, pending: {id, revision})

    assert_receive {Server, ^root, {:activity, %{ref: ^ref}, {:message, {:answer, "November"}}}},
                   3_000

    assert {:error, :stale_pending} =
             Server.input(root, "duplicate", activity: ref, pending: {id, revision})

    assert {:ok, _} = Server.signal_activity(root, ref, :ping)
    assert_receive {Server, ^root, {:activity, %{ref: ^ref}, {:message, :pong}}}, 3_000
  end

  for lose_coordinator <- [false, true] do
    @lose_coordinator lose_coordinator
    test "a terminal event survives a full queue with coordinator loss #{@lose_coordinator}" do
      root = start_supervised!({Server, agent: ManualAgent, consumer: self()})
      assert_receive {Server, ^root, {:activity, %{key: :work, ref: ref}, :started}}, 3_000
      {:ok, worker} = Server.activity_server(root, :work)
      {:ok, reporter} = Server.activity_server(root, :reporter)
      {coordinator, _token} = :sys.get_state(root).activity_connection
      :sys.suspend(root)

      try do
        :ok = GenServer.call(reporter, {:report, :first})
        Process.exit(worker, :kill)
        # Observing the terminal state puts the crash before the flood.
        assert_failed(coordinator, ref, System.monotonic_time(:millisecond) + 3_000)
        for n <- 1..270, do: :ok = GenServer.call(reporter, {:report, n})
        GenServer.call(coordinator, :list)
        if @lose_coordinator, do: Process.exit(coordinator, :kill)
      after
        :sys.resume(root)
      end

      assert_receive {Server, ^root, {:activity, %{ref: ^ref}, {:failed, :killed}}}, 3_000
    end
  end

  defp assert_failed(coordinator, ref, deadline) do
    case Activities.view(coordinator, ref) do
      {:ok, %{status: :failed}} ->
        :ok

      _ ->
        assert System.monotonic_time(:millisecond) < deadline
        Process.sleep(5)
        assert_failed(coordinator, ref, deadline)
    end
  end

  defmodule Transport do
    def capabilities(_, _), do: MapSet.new([:stream, :pull_transport])

    def open(_, opts) do
      send(opts[:observer], {:stream_opened, self()})
      receive do: (:stream_ready -> :ok)
      {:ok, %{observer: opts[:observer], phase: 0}, %{}}
    end

    def request_transport_item(%{phase: 0} = state) do
      send(self(), {:chunk, ProviderEvent.delta("preview")})
      {:ok, %{state | phase: 1}}
    end

    def request_transport_item(state), do: {:ok, state}
    def handle_transport({:chunk, event}, state), do: {:ok, [event], state}
    def handle_transport(_, state), do: {:ignore, state}
    def cancel(state, _), do: send(state.observer, :stream_cancelled)
  end

  defmodule Model do
    def generate(%{prompt: "work stream"}, context, _) do
      Spectre.Server.Stream.run(
        %{
          selection: %{level: :test, model: Transport},
          descriptor: %{id: "activity_mount-generation"},
          provider_opts: []
        },
        %{planning: false, preview: :auto},
        context,
        stream_adapter: {Transport, observer: context.identity.observer}
      )
    end

    def generate(request, context, _) do
      send(
        context.identity.observer,
        {:generation, context.activity_mount.id, self(), context.routing.scope}
      )

      receive do
        :finish -> {:generated, %{text: request.prompt}}
      end
    end
  end

  # Protocol fixture injects a fake model and process identities into the internal runtime.
  # Public automatic startup is exercised by managed Activity integration tests.
  defp start do
    start_supervised!(
      {Spectre.Server.Runtime,
       agent: Root, consumer: self(), identity: %{observer: self()}, services: [generate: Model]}
    )
  end

  test "mounted callbacks use independent runtimes, parallel workers and scoped events" do
    root = start()
    assert_receive {:activity_mount_started, :work, first}
    assert_receive {:activity_mount_started, :other, second}
    assert first != second and first != root
    assert {:ok, ^first} = Server.activity_server(root, :work)
    assert {:ok, _} = Server.input(root, "work now")
    assert_receive {:activity_mount_flow, :work, ^first, {:activity_mount, :work}}, 2000
    assert_receive {:generation, :work, worker_a, {:activity_mount, :work}}, 2000
    assert {:ok, _} = Server.input(root, "other now")
    assert_receive {:generation, :other, worker_b, {:activity_mount, :other}}, 2000
    assert {:ok, ping} = Server.input(root, "ping")
    assert_receive {Server, ^root, {:response, ^ping, "pong", []}}, 2000
    send(worker_b, :finish)
    send(worker_a, :finish)

    assert_receive {Server, ^root,
                    {:activity, %{type: {:mount, :other}, key: :other},
                     {:output, {:response, _, "other now", []}}}},
                   2000

    assert_receive {Server, ^root,
                    {:activity, %{type: {:mount, :work}, key: :work},
                     {:output, {:response, _, "work now", []}}}},
                   2000

    assert Server.status(first).assigns.count == 1
    assert Server.status(second).assigns.count == 1
    assert Server.status(root).assigns == %{}
  end

  test "targeted routing cannot select root or sibling flows" do
    root = start()
    assert {:ok, _} = Server.input(root, "ping", activity: :work)

    assert_receive {Server, ^root,
                    {:activity, %{type: {:mount, :work}, key: :work},
                     {:output, {:response, _, "activity_mount unmatched", []}}}},
                   2000

    assert {:ok, _} = Server.input(root, "other", activity: :work)

    assert_receive {Server, ^root,
                    {:activity, %{type: {:mount, :work}, key: :work},
                     {:output, {:response, _, "activity_mount unmatched", []}}}},
                   2000

    assert {:error, :unknown_activity_mount} = Server.input(root, "x", activity: :missing)
  end

  test "helper delegates and returns acceptance; native OTP callbacks preserve mount context" do
    root = start()
    {:ok, activity_mount} = Server.activity_server(root, :work)
    assert {:ok, _} = Server.input(root, "delegate")
    assert_receive {:delegation, {:delegated, %{activity_mount: :work, interaction: _}}}, 2000
    assert_receive {:generation, :work, worker, _}, 2000
    send(worker, :finish)
    GenServer.cast(activity_mount, :tick)
    assert GenServer.call(activity_mount, :context).assigns.ticks == 1
    send(activity_mount, :tick)
    ctx = GenServer.call(activity_mount, :context)
    assert ctx.assigns.ticks == 2
    assert ctx.routing.scope == {:activity_mount, :work}
    assert ctx.routing.route.owner == Work
  end

  test "stopping the agent stops its Activity subtree" do
    root = start()
    {:ok, activity_mount} = Server.activity_server(root, :work)
    monitor = Process.monitor(activity_mount)
    GenServer.stop(root)
    assert_receive {:DOWN, ^monitor, :process, ^activity_mount, _}, 2000
  end

  test "activity_mount stream previews bypass callbacks and still close after owner death" do
    root = start()
    {:ok, child} = Server.activity_server(root, :work)
    assert_receive {:activity_mount_started, :work, ^child}
    {:ok, input} = Server.input(root, "work stream", activity: :work)
    assert_receive {:stream_opened, worker}, 2000
    monitor = Process.monitor(worker)
    send(worker, :stream_ready)

    assert_receive {Server, ^root,
                    {:activity, %{type: {:mount, :work}, key: :work},
                     {:output, {:preview, ^input, "activity_mount-generation", "preview"}}}},
                   2000

    refute_receive {:activity_mount_event, :work, {:preview, _, _, _}}
    assert Process.alive?(worker)
    Process.exit(child, :kill)
    assert_receive {:activity_mount_started, :work, new_child}, 2000
    assert new_child != child

    assert_receive {Server, ^root,
                    {:activity, %{type: {:mount, :work}, key: :work},
                     {:output,
                      {:preview_end, ^input, "activity_mount-generation",
                       {:error, :stream_interrupted}}}}},
                   2000

    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 2000
    assert_receive :stream_cancelled, 2000
    refute_receive {:activity_mount_event, :work, {:preview_end, _, _, _}}
  end

  test "targeted input to a blocked activity_mount does not block its root or sibling" do
    root = start()
    {:ok, child} = Server.activity_server(root, :work)
    blocked = Task.async(fn -> GenServer.call(child, :block) end)
    assert_receive {:blocked, ^child}
    input = Task.async(fn -> Server.input(root, "work", activity: :work) end)
    assert Server.status(root).busy == false
    {:ok, ping} = Server.input(root, "ping")
    assert_receive {Server, ^root, {:response, ^ping, "pong", []}}, 2000
    {:ok, _} = Server.input(root, "other", activity: :other)
    assert_receive {:generation, :other, other_worker, _}, 2000
    send(other_worker, :finish)
    send(child, :release)
    assert Task.await(blocked) == :ok
    assert {:ok, _} = Task.await(input)
    assert_receive {:generation, :work, worker, _}, 2000
    send(worker, :finish)
  end

  test "unrelated Server messages still reach native callbacks" do
    root = start()
    event = {Server, self(), {:response, "foreign", "text", []}}
    send(root, event)
    assert_receive {:application_message, ^event}, 2000
  end

  test "nonportable delegation is rejected before acquisition without crashing the root" do
    root = start()
    {:ok, id} = Server.input(root, "bad delegate")
    assert_receive {Server, ^root, {:callback_error, ^id, :handle_flow, _}}, 2000
    assert Process.alive?(root)
    refute_receive {:generation, :work, _, _}
  end

  test "invalid shared GAM configuration reports a structured startup failure" do
    Process.flag(:trap_exit, true)

    assert {:error, :gam_requires_configuration_not_bridge} =
             Server.start_link(agent: Root, gam: {Server.GAM, []})
  end

  test "Activity pre-route does not execute Agent turn handlers" do
    assert :cont =
             PreRoute.handle(Root, Spectre.Input.new("ping"), %{
               activity_mount: %{id: :work}
             })
  end

  test "mounted input uses the registered worker and reports the disappearance of its supervisor" do
    alias Spectre.Server.ActivityMounts
    root = start()
    supervisor = :sys.get_state(root).activity_mount_supervisor
    assert {:ok, _} = ActivityMounts.input(supervisor, :work, "work")
    assert_receive {:generation, :work, worker, _}, 2000
    send(worker, :finish)
    assert {:error, :unknown_activity_mount} = ActivityMounts.input(supervisor, :absent, "")
    assert {:error, :activity_mount_not_running} = ActivityMounts.input(nil, :work, "")
    {:ok, stopped} = Supervisor.start_link([], strategy: :one_for_one)
    :ok = Supervisor.stop(stopped)

    assert {:error, :activity_mount_supervisor_unavailable} =
             ActivityMounts.lookup(stopped, :work)

    assert :ok = ActivityMounts.stop(stopped)
  end
end
