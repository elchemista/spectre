defmodule Spectre.Server.DiskLogTest do
  use ExUnit.Case, async: false
  alias Spectre.Server.Store.Disk

  @moduletag :tmp_dir

  test "small changes append a single key and compaction preserves CAS revision fences", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "coordination")
    pid = start_supervised!({Disk, path: path})
    payload = String.duplicate("x", 16_000)
    assert {:ok, 1} = Disk.put_new(pid, "big", payload)
    first = File.read!(path)
    assert {:ok, 2} = Disk.put_new(pid, "counter", 2)
    second = File.read!(path)
    assert String.starts_with?(second, first)
    assert byte_size(second) - byte_size(first) < 512

    for n <- 3..66 do
      assert {:ok, ^n} = Disk.compare_and_swap(pid, "counter", n - 1, n)
    end

    refute String.starts_with?(File.read!(path), first)
    :ok = Disk.delete(pid, "counter", 66)
    :ok = stop_supervised(Disk)
    pid = start_supervised!({Disk, path: path})
    assert {:ok, %{revision: 1, value: ^payload}} = Disk.fetch(pid, "big")
    assert :not_found = Disk.fetch(pid, "counter")
    assert {:ok, 68} = Disk.put_new(pid, "counter", 0)
  end

  test "a partial final record is rolled back, while a complete corrupt record fails closed", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "coordination")
    pid = start_supervised!({Disk, path: path})
    assert {:ok, 1} = Disk.put_new(pid, :key, "one")
    original = File.read!(path)
    assert {:ok, 2} = Disk.compare_and_swap(pid, :key, 1, "two")
    :ok = stop_supervised(Disk)
    bytes = File.read!(path)
    size = byte_size(bytes) - 1
    <<partial::binary-size(^size), last>> = bytes
    File.write!(path, partial)
    pid = start_supervised!({Disk, path: path})
    assert File.read!(path) == original
    assert {:ok, 2} = Disk.compare_and_swap(pid, :key, 1, "other")
    :ok = stop_supervised(Disk)
    File.write!(path, <<partial::binary, Bitwise.bxor(last, 1)>>)
    Process.flag(:trap_exit, true)
    assert {:error, :invalid_store_snapshot} = Disk.start_link(path: path)
  end

  test "combined logical size remains bounded across appends, deletes and restarts", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "coordination")
    pid = start_supervised!({Disk, path: path, max_bytes: 620})
    data = String.duplicate("x", 250)
    assert {:ok, 1} = Disk.put_new(pid, :a, data)
    assert {:error, :store_capacity_exceeded} = Disk.put_new(pid, :b, data)
    assert :ok = Disk.delete(pid, :a, 1)
    assert {:ok, 3} = Disk.put_new(pid, :b, data)
    :ok = stop_supervised(Disk)
    pid = start_supervised!({Disk, path: path, max_bytes: 620})
    assert {:ok, %{revision: 3}} = Disk.fetch(pid, :b)
    assert {:error, :store_capacity_exceeded} = Disk.put_new(pid, :a, data)
  end
end
