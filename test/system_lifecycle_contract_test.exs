defmodule SpectreSystemLifecycleContractTest do
  use ExUnit.Case, async: false

  alias Spectre.Journal.Buffer
  alias Spectre.Router.SemanticCache.Learned
  alias Spectre.Router.SemanticCache.Owner

  @application_children [
    Spectre.Server.Registry,
    Spectre.Server.Supervisor,
    Spectre.Server.TaskSupervisor,
    Spectre.Stack.Runtime.ResourceCache,
    Spectre.Router.SemanticCache.Owner,
    Spectre.Journal.TaskSupervisor,
    Buffer
  ]

  test "the application starts every runtime owner and restarts crashed children without leaks" do
    supervisor = Process.whereis(Spectre.ApplicationSupervisor)
    assert is_pid(supervisor)
    assert Process.alive?(supervisor)

    for child <- @application_children do
      pid = Process.whereis(child)
      assert is_pid(pid), "#{inspect(child)} was not started"
      assert Process.alive?(pid)
    end

    assert {:ok, collection} =
             Owner.new_collection(dimensions: 2, metric: :cosine, index: :flat)

    collection_owner = collection.store_state.owner
    collection_monitor = Process.monitor(collection_owner)

    key = {{:agent, __MODULE__}, :owner_crash_contract}
    index = %{collection: collection, inserted_at: 1}
    assert {:ok, ^index} = Owner.cache_index(Learned, key, index, 4)

    Process.exit(collection_owner, :kill)
    assert_receive {:DOWN, ^collection_monitor, :process, ^collection_owner, :killed}

    assert :removed =
             eventually(fn ->
               if :ets.lookup(Learned, key) == [], do: :removed
             end)

    assert_application_supervisor(supervisor)

    assert {:ok, replacement_collection} =
             Owner.new_collection(dimensions: 2, metric: :cosine, index: :flat)

    replacement_collection_owner = replacement_collection.store_state.owner
    replacement_collection_monitor = Process.monitor(replacement_collection_owner)
    replacement_index = %{collection: replacement_collection, inserted_at: 2}
    assert {:ok, ^replacement_index} = Owner.cache_index(Learned, key, replacement_index, 4)

    old_owner = Process.whereis(Owner)
    owner_monitor = Process.monitor(old_owner)
    Process.exit(old_owner, :kill)

    assert_receive {:DOWN, ^owner_monitor, :process, ^old_owner, :killed}

    assert_receive {:DOWN, ^replacement_collection_monitor, :process,
                    ^replacement_collection_owner, _reason}

    new_owner = eventually(fn -> replacement_pid(Owner, old_owner) end)
    # Registration precedes init completion: synchronize before inspecting its ETS tables.
    :sys.get_state(new_owner)
    assert :ets.info(Learned, :owner) == new_owner
    assert_application_supervisor(supervisor)

    old_task_supervisor = Process.whereis(Spectre.Journal.TaskSupervisor)
    task_monitor = Process.monitor(old_task_supervisor)
    Process.exit(old_task_supervisor, :kill)
    assert_receive {:DOWN, ^task_monitor, :process, ^old_task_supervisor, :killed}

    assert is_pid(
             eventually(fn ->
               replacement_pid(Spectre.Journal.TaskSupervisor, old_task_supervisor)
             end)
           )

    assert_application_supervisor(supervisor)

    old_buffer = Process.whereis(Buffer)
    buffer_monitor = Process.monitor(old_buffer)
    Process.exit(old_buffer, :kill)
    assert_receive {:DOWN, ^buffer_monitor, :process, ^old_buffer, :killed}

    new_buffer =
      eventually(fn -> replacement_pid(Buffer, old_buffer) end)

    assert %{queue_depth: 0, running_count: 0, running?: false} =
             Buffer.stats(new_buffer)

    assert_application_supervisor(supervisor)
  end

  defp replacement_pid(name, old_pid) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old_pid -> pid
      _other -> nil
    end
  end

  defp assert_application_supervisor(supervisor) do
    assert Process.whereis(Spectre.ApplicationSupervisor) == supervisor
    assert Process.alive?(supervisor)
  end

  defp eventually(fun, attempts \\ 100)

  defp eventually(fun, attempts) when attempts > 0 do
    case fun.() do
      nil ->
        Process.sleep(10)
        eventually(fun, attempts - 1)

      [] when attempts > 1 ->
        []

      value ->
        value
    end
  end

  defp eventually(fun, 0), do: flunk("condition did not become true: #{inspect(fun)}")
end
