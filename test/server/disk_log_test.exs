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

  test "a final append with zeroed sectors rolls back, other damage fails closed", %{tmp_dir: dir} do
    path = Path.join(dir, "coordination")
    pid = start_supervised!({Disk, path: path})
    assert {:ok, 1} = Disk.put_new(pid, :key, "one")
    original = File.read!(path)
    assert {:ok, 2} = Disk.compare_and_swap(pid, :key, 1, String.duplicate("x", 2_000))
    :ok = stop_supervised(Disk)
    bytes = File.read!(path)
    start = byte_size(original)
    size = byte_size(bytes)
    first = (div(start, 512) + 1) * 512
    last = div(size - 16, 512) * 512

    for cut <- [start, first, last] do
      File.write!(path, binary_part(bytes, 0, cut) <> :binary.copy(<<0>>, size - cut))
      pid = start_supervised!({Disk, path: path})
      assert {:ok, %{revision: 1, value: "one"}} = Disk.fetch(pid, :key)
      assert File.read!(path) == original
      :ok = stop_supervised(Disk)
    end

    Process.flag(:trap_exit, true)
    middle = start + 100
    <<head::binary-size(^middle), byte, rest::binary>> = bytes
    zeroed = binary_part(bytes, 0, last - 512) <> :binary.copy(<<0>>, 512)

    for damaged <- [
          # A zero byte alone cannot be an entire append.
          original <> <<0>>,
          original <> <<"SPF1", 0xFF>>,
          original <> <<"SPF1", 45::32, 0>>,
          # A flipped byte in a complete record.
          <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>,
          # A zeroed sector followed by data that did reach the disk.
          zeroed <> binary_part(bytes, last, size - last),
          # Zeros in the installed snapshot, which was replaced atomically.
          binary_part(original, 0, 60) <> :binary.copy(<<0>>, start - 60)
        ] do
      File.write!(path, damaged)
      assert {:error, :invalid_store_snapshot} = Disk.start_link(path: path)
      assert File.read!(path) == damaged
    end
  end

  test "a zeroed sector splitting the header must agree with the surviving length", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "log")
    pid = start_supervised!({Disk, path: path})
    assert {:ok, 1} = Disk.put_new(pid, :key, "")
    padding = 504 - File.stat!(path).size
    :ok = stop_supervised(Disk)
    File.rm!(path)

    pid = start_supervised!({Disk, path: path})
    assert {:ok, 1} = Disk.put_new(pid, :key, String.duplicate("x", padding))
    original = File.read!(path)
    assert byte_size(original) == 504
    assert {:ok, 2} = Disk.compare_and_swap(pid, :key, 1, "two")
    :ok = stop_supervised(Disk)
    <<prefix::binary-size(512), tail::binary>> = File.read!(path)
    torn = prefix <> :binary.copy(<<0>>, byte_size(tail))

    Process.flag(:trap_exit, true)
    File.write!(path, torn <> <<0>>)
    assert {:error, :invalid_store_snapshot} = Disk.start_link(path: path)
    assert File.read!(path) == torn <> <<0>>

    File.write!(path, torn)
    start_supervised!({Disk, path: path})
    assert File.read!(path) == original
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
