defmodule Spectre.Server.StorageLockTest do
  use ExUnit.Case, async: true
  alias Spectre.Server.GAM.Managed.StorageLock

  @tag :tmp_dir
  test "symlink aliases share a lock and a successor can acquire it after the old runtime drains",
       %{tmp_dir: path} do
    directory = Path.join(path, "store")
    alias_path = Path.join(path, "alias")
    File.mkdir!(directory)
    File.ln_s!(directory, alias_path)

    runtime =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    monitor = Process.monitor(runtime)

    original =
      start_supervised!({StorageLock, path: directory, runtime: runtime},
        id: :original,
        restart: :temporary
      )

    assert {:error, {:managed_storage_path_in_use, _}} =
             start_supervised({StorageLock, path: alias_path}, id: :contender)

    send(runtime, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^runtime, :normal}
    owner = self()

    successor =
      Task.async(fn ->
        send(owner, :starting_successor)
        {:ok, lock} = StorageLock.start_link(path: alias_path, runtime: owner)
        send(owner, {:acquired, lock})

        receive do
          :release -> GenServer.stop(lock)
        end
      end)

    assert_receive :starting_successor
    GenServer.stop(original)
    assert_receive {:acquired, next}, 5000
    assert Process.alive?(next)
    send(successor.pid, :release)
    assert :ok = Task.await(successor)

    assert {:error, {:invalid_managed_storage_directory, _}} =
             start_supervised({StorageLock, path: Path.join(path, "absent")}, id: :missing)
  end
end
