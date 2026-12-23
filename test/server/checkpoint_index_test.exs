defmodule Spectre.Server.CheckpointIndexTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Spectre.Canonical.Value
  alias Spectre.Server
  alias Spectre.Server.{Checkpoint, Inbox}
  alias Spectre.Server.GAM.Managed.Store
  alias Spectre.Server.Runtime.{Results, Workers}

  @fields {:seen_events, :seen_event_order}

  defmodule App do
    use Spectre.Server

    def handle_result(:delivered, id, ctx),
      do: ctx |> assign(:last, id) |> no_response()
  end

  defmodule Agent do
    def __spectre_config__, do: []
    def __spectre_server__, do: Spectre.Server.CheckpointIndexTest.App
  end

  defp window(order) do
    %{
      seen_event_order: order,
      seen_events: Map.from_keys(order, true),
      opts: [max_seen_events: 160],
      assigns: %{seen_events: :nested, seen_event_order: ["unchanged"]}
    }
  end

  defp check_encoding(window, cache) do
    assert {:ok, bytes} = Checkpoint.encode_value(window)
    assert {:ok, ^bytes, next} = Value.encode_indexed_map(window, [], @fields, cache)
    assert {:ok, ^window} = Checkpoint.decode_snapshot(bytes)
    next
  end

  property "append, eviction, replacement and reordering match the reference codec byte for byte" do
    check all(ids <- list_of(integer(0..65_535), length: 48), max_runs: 12) do
      initial = window(for i <- 1..128, do: <<i::16>>)
      cache = check_encoding(initial, nil)
      assert cache

      Enum.reduce(ids, {initial, cache}, fn id, {state, cache} ->
        next = Inbox.mark_seen(state, <<id::16>>)
        updated = check_encoding(next, cache)
        assert updated
        {next, updated}
      end)
    end
  end

  property "mixed lengths can add, rotate and remove entire groups without changing v1 bytes" do
    check all(ids <- list_of(binary(max_length: 50), length: 64), max_runs: 10) do
      initial = window(for i <- 1..128, do: <<i, 0::size(rem(i, 8))-unit(8)>>)
      cache = check_encoding(initial, nil)

      Enum.reduce(ids, {initial, cache}, fn id, {state, cache} ->
        next = Inbox.mark_seen(state, id)
        updated = check_encoding(next, cache)
        assert updated
        {next, updated}
      end)
    end
  end

  test "an incremental append respects the exact byte budget even when lengths change" do
    ids = for i <- 1..128, do: <<i>>
    first = window(ids)
    cache = check_encoding(first, nil)
    last = :binary.copy("x", 1_048_576 - 128 * 6 - 5)
    full = Inbox.mark_seen(first, last)
    assert exact = check_encoding(full, cache)
    assert check_encoding(Inbox.mark_seen(full, "overflow"), exact) == nil
    assert check_encoding(Inbox.mark_seen(first, last <> "x"), cache) == nil
  end

  test "changing only order, rotating the first ID and mixed widths invalidate stale entries" do
    [oldest | retained] = ids = for i <- 1..160, do: <<i>>
    first = window(ids)
    cache = check_encoding(first, nil)
    assert check_encoding(first, cache) == cache
    refreshed = Inbox.mark_seen(first, oldest)
    assert refreshed.seen_event_order == retained ++ [oldest]
    assert check_encoding(refreshed, cache)
    assert check_encoding(Inbox.mark_seen(first, <<60>>), cache)
    assert check_encoding(Inbox.mark_seen(first, <<0>>), cache)
    assert check_encoding(Inbox.mark_seen(first, <<255>>), cache)

    mixed = Inbox.mark_seen(first, "external-event")
    mixed_cache = check_encoding(mixed, cache)
    assert check_encoding(Inbox.mark_seen(mixed, "other"), mixed_cache)
    assert check_encoding(window(Enum.reverse(ids)), cache)
    assert check_encoding(window(Enum.take(ids, 140)), cache)
  end

  test "small, irregular and oversized windows fall back without changing the projection" do
    [oldest | retained] = ids = for i <- 1..128, do: <<i>>
    state = window(ids)
    cache = check_encoding(state, nil)

    for other <- [
          window(retained),
          window([:other | ids]),
          window([:binary.copy("x", 1_048_576) | ids]),
          %{state | seen_event_order: [oldest, oldest | Enum.drop(ids, 2)]},
          %{state | seen_event_order: retained},
          %{state | seen_events: Map.put(state.seen_events, oldest, false)}
        ] do
      assert check_encoding(other, cache) == nil
    end
  end

  test "cached fields respect exact prefix, collection and depth errors" do
    state = window(for i <- 1..128, do: <<i::16>>)
    cache = check_encoding(state, nil)
    {:ok, bytes} = Checkpoint.encode_value(state)

    for opts <- [
          [max_bytes: 128],
          [max_bytes: byte_size(bytes) - 1],
          [max_collection_size: 127],
          [max_depth: 1]
        ] do
      assert {:error, _} = error = Value.encode_budgeted(state, opts)
      assert ^error = Value.encode_indexed_map(state, opts, @fields, cache)
      assert ^error = Value.validate_indexed_map(state, opts, @fields, cache)
    end

    assert :ok = Value.validate_indexed_map(state, [max_bytes: byte_size(bytes)], @fields, cache)
  end

  test "a full legacy checkpoint preserves delivery order, deduplication and eviction on restart" do
    store = start_supervised!({Store, []})
    opts = [agent: Agent, checkpoint: {Store, store, :window}]
    {:ok, initial} = Server.Runtime.start_link(opts)
    :ok = Server.deliver(initial, "first", :delivered, :initial)
    GenServer.stop(initial)
    {:ok, %{revision: rev, value: bytes}} = Store.fetch(store, :window)
    {:ok, old} = Checkpoint.decode_snapshot(bytes)
    [oldest, second | _] = ids = for i <- 1..4_096, do: <<i::32>>
    legacy = %{old | seen_event_order: ids, seen_events: Map.from_keys(ids, true)}
    {:ok, reference} = Checkpoint.encode_value(legacy)
    {:ok, _} = Store.compare_and_swap(store, :window, rev, reference)

    {:ok, root} = Server.Runtime.start_link(opts)
    :ok = Server.deliver(root, oldest, :delivered, :duplicate)
    assert Server.status(root).assigns.last == :initial
    :ok = Server.deliver(root, <<0::32>>, :delivered, :new)
    :ok = Server.deliver(root, <<4097::32>>, :delivered, :last)
    GenServer.stop(root)

    {:ok, %{value: saved}} = Store.fetch(store, :window)
    assert {:ok, projection} = Checkpoint.decode_snapshot(saved)
    assert {:ok, ^saved} = Checkpoint.encode_value(projection)
    refute Map.has_key?(projection, :seen_index_cache)
    assert projection.seen_event_order == Enum.drop(ids, 2) ++ [<<0::32>>, <<4097::32>>]
    assert projection.seen_events == Map.from_keys(projection.seen_event_order, true)

    {:ok, restored} = Server.Runtime.start_link(opts)
    :ok = Server.deliver(restored, <<0::32>>, :delivered, :duplicate)
    assert Server.status(restored).assigns.last == :last

    for id <- [oldest, second] do
      :ok = Server.deliver(restored, id, :delivered, id)
      assert Server.status(restored).assigns.last == id
    end

    GenServer.stop(restored)
  end

  test "workers receive execution inputs without the owner's coordination state" do
    state = %{
      opts: [],
      active_command: nil,
      workers: %{},
      activity: nil,
      outbox: %{},
      private: :secret,
      seen_event_order: ["id"],
      seen_events: %{"id" => true},
      seen_index_cache: :cache,
      queue: :queue.new(),
      pending: %{},
      assigns: %{value: 1}
    }

    started = Workers.start(state, :route, nil, nil, [timeout: :infinity], &Function.identity/1)
    [{ref, worker}] = Map.to_list(started.workers)
    assert_receive {Server.Runtime, ^ref, :result, snapshot}, 2_000
    Process.demonitor(worker.monitor, [:flush])
    assert snapshot == %{assigns: state.assigns, active_command: nil, opts: [], activity: nil}
  end

  test "a detached memory result still reports errors without acquiring another revision" do
    state = %{consumer: self(), activity: nil, opts: [checkpoint: :must_not_write], outbox: %{}}
    worker = %{kind: :remember, command_id: nil, event: %{id: "turn"}}
    assert Results.receive_result(state, worker, :ok) == state
    assert Results.receive_result(state, worker, {:error, :failed}) == state
    assert_receive {Server, _, {:memory_error, "turn", {:error, :failed}}}
  end
end
