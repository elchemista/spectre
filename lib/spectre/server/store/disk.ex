defmodule Spectre.Server.Store.Disk do
  @moduledoc """
  Single-owner, versioned coordination log.

  The first write installs a checksummed snapshot by atomic rename. Subsequent
  mutations append one synced record. Compaction replaces the file atomically
  after 64 records or before the log exceeds twice the snapshot budget plus
  framing. Older SPSS1 snapshots upgrade on the first successful write.
  A partial append is truncated to the last complete frame on reopen. This
  includes a plausible final frame with zero-filled trailing sectors. This
  pattern cannot distinguish an interrupted write from later zeroing of the
  same bytes. Other checksum errors and invalid sequences stop startup.

  Values are portable data. CAS revisions never repeat after deletion or
  restart. Keep one owner per file on a local filesystem. A failed durability
  barrier stops the owner. Reopen and inspect the recovered state before retrying.
  """
  use GenServer
  @behaviour Spectre.Server.Store

  alias ExGAM.Canonical.Value
  alias ExGAM.Ledger.Store.Disk.FileIO
  alias Spectre.Server.Store.Page

  @magic "SPSL1"
  @frame_header 44
  @max_updates 64
  @sector 512
  @min_zero_run 16
  @default_max_bytes 16 * 1_024 * 1_024

  @spec child_spec(keyword()) :: Supervisor.child_spec()

  @doc """
  Starts a single local owner using the required `:path` to the snapshot file.

  Set `:name` to register the owner or `:max_bytes` to change its 16 MiB
  snapshot payload limit. An absent snapshot starts empty. A path with an
  existing owner or invalid snapshot stops startup with an error.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @impl Spectre.Server.Store
  def fetch(store, key), do: GenServer.call(store, {:fetch, key})
  @impl Spectre.Server.Store
  def put_new(store, key, value), do: GenServer.call(store, {:put_new, key, value}, :infinity)

  @impl Spectre.Server.Store
  def compare_and_swap(store, key, expected_revision, value),
    do: GenServer.call(store, {:cas, key, expected_revision, value}, :infinity)

  @impl Spectre.Server.Store
  def delete(store, key, expected_revision),
    do: GenServer.call(store, {:delete, key, expected_revision}, :infinity)

  @impl Spectre.Server.Store
  def list(store, prefix, opts \\ []),
    do: GenServer.call(store, {:list, prefix, opts}, :infinity)

  @impl true
  def init(opts) do
    with {:ok, path, max_bytes} <- options(opts),
         :ok <- FileIO.ensure_directory(Path.dirname(path)),
         {:ok, owner_key} <- owner_key(path),
         :yes <- :global.register_name(owner_key, self()),
         {:ok, entries, sequence, log_size, count} <- read(path, max_bytes) do
      sizes = Map.new(entries, fn {key, value} -> {key, entry_size(key, value)} end)

      {:ok,
       %{
         path: path,
         max_bytes: max_bytes,
         entries: entries,
         sequence: sequence,
         sizes: sizes,
         entries_size: Enum.sum(Map.values(sizes)),
         log_size: log_size,
         updates: count,
         index: Page.index(Map.keys(entries))
       }}
    else
      :no -> {:stop, :store_path_in_use}
      {:error, reason} -> {:stop, reason}
    end
  end

  # Resolve directory identity through the filesystem rather than the spelling
  # of its path. Symlinked ancestors must not create two local writers for the
  # same directory entry. Atomic snapshot replacement changes the file inode,
  # so the lock belongs to the physical parent and basename, not to that inode.
  defp owner_key(path) do
    case File.stat(Path.dirname(path)) do
      {:ok, %File.Stat{type: :directory, inode: inode, major_device: major, minor_device: minor}} ->
        {:ok, {__MODULE__, node(), major, minor, inode, Path.basename(path)}}

      {:ok, _stat} ->
        {:error, :invalid_store_directory}

      {:error, reason} ->
        {:error, {:store_directory_stat_failed, reason}}
    end
  end

  @impl true
  def handle_call({:fetch, key}, _from, state) do
    {:reply, Map.get(state.entries, key, :not_found) |> found(), state}
  end

  def handle_call({:list, prefix, opts}, _from, state),
    do: {:reply, Page.read(state.index, &Map.fetch!(state.entries, &1), prefix, opts), state}

  def handle_call({:put_new, key, value}, _from, state) do
    if Map.has_key?(state.entries, key) do
      {:reply, {:error, :exists}, state}
    else
      commit(state, key, value, Page.put(state.index, key))
    end
  end

  def handle_call({:cas, key, expected, value}, _from, state) do
    case Map.get(state.entries, key) do
      %{revision: ^expected} -> commit(state, key, value, state.index)
      _ -> {:reply, {:error, :conflict}, state}
    end
  end

  def handle_call({:delete, key, expected}, _from, state) do
    case Map.get(state.entries, key) do
      %{revision: ^expected} ->
        persist(state, key, nil, :ok, Page.delete(state.index, key))

      _ ->
        {:reply, {:error, :conflict}, state}
    end
  end

  defp found(:not_found), do: :not_found
  defp found(entry), do: {:ok, entry}

  defp commit(state, key, value, index) do
    revision = state.sequence + 1
    persist(state, key, %{revision: revision, value: value}, {:ok, revision}, index)
  end

  defp snapshot(entries, sequence), do: %{version: 2, entries: entries, sequence: sequence}

  # Canonical v1 maps have fixed-width counts. The size of an entry is
  # independent of its position. Include the current sequence in the overhead.
  defp overhead(sequence), do: byte_size(Value.encode!(snapshot(%{}, sequence)))

  defp entry_size(key, entry),
    do:
      byte_size(Value.encode!(snapshot(%{key => entry}, 0), max_bytes: 0xFFFF_FFFF)) - overhead(0)

  defp persist(state, key, entry, reply, index) do
    sequence = state.sequence + 1
    delta = snapshot(%{key => entry}, sequence)

    with {:ok, bytes} <- Value.encode(delta, max_bytes: state.max_bytes),
         size = if(entry, do: byte_size(bytes) - overhead(sequence), else: 0),
         total = state.entries_size - Map.get(state.sizes, key, 0) + size,
         true <- total + overhead(sequence) <= state.max_bytes do
      entries = update_entry(state.entries, key, entry)
      sizes = update_entry(state.sizes, key, if(entry, do: size))

      case store_record(state, bytes, entries, sequence) do
        {:ok, log_size, updates} ->
          {:reply, reply,
           %{
             state
             | entries: entries,
               sequence: sequence,
               index: index,
               sizes: sizes,
               entries_size: total,
               log_size: log_size,
               updates: updates
           }}

        {:error, reason} ->
          {:stop, {:store_write_failed, reason}, {:error, reason}, state}
      end
    else
      false ->
        {:reply, {:error, :store_capacity_exceeded}, state}

      {:error, {:canonical_value_too_large, _, _}} ->
        {:reply, {:error, :store_capacity_exceeded}, state}

      {:error, reason} ->
        {:reply, {:error, {:nonportable_store_value, reason}}, state}
    end
  end

  defp update_entry(map, key, nil), do: Map.delete(map, key)
  defp update_entry(map, key, value), do: Map.put(map, key, value)

  defp store_record(state, bytes, entries, sequence) do
    size = state.log_size + @frame_header + byte_size(bytes)

    if state.log_size == 0 or state.updates >= @max_updates or size > log_limit(state.max_bytes) do
      with {:ok, snapshot} <-
             Value.encode(snapshot(entries, sequence), max_bytes: state.max_bytes),
           :ok <- write(state.path, snapshot) do
        {:ok, byte_size(@magic) + @frame_header + byte_size(snapshot), 0}
      end
    else
      with :ok <- append(state.path, state.log_size, frame(bytes)) do
        {:ok, size, state.updates + 1}
      end
    end
  end

  defp log_limit(max), do: 2 * max + 2 * @frame_header + byte_size(@magic)

  defp frame(bytes) do
    size = byte_size(bytes)
    [frame_prefix(size), :crypto.hash(:sha256, bytes), bytes]
  end

  defp frame_prefix(size), do: <<"SPF1", size::32, Bitwise.bnot(size)::32>>

  defp sync_record(io, record) do
    with :ok <- :file.write(io, record), do: :file.sync(io)
  end

  defp append(path, offset, record) do
    with {:ok, %File.Stat{type: :regular, size: ^offset}} <- File.lstat(path),
         {:ok, io} <- :file.open(String.to_charlist(path), [:raw, :binary, :read, :write]) do
      result =
        case :file.position(io, :eof) do
          {:ok, ^offset} -> sync_record(io, record)
          _ -> {:error, :unexpected_store_length}
        end

      close = :file.close(io)
      with :ok <- result, do: close
    else
      {:ok, _} -> {:error, :unexpected_store_length}
      {:error, _} = error -> error
    end
  end

  defp options(opts) do
    path = Keyword.get(opts, :path)
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)

    if is_binary(path) and byte_size(path) > 0 and is_integer(max_bytes) and max_bytes > 0,
      do: {:ok, Path.expand(path), max_bytes},
      else: {:error, :invalid_store_options}
  end

  defp read(path, max_bytes) do
    limit = log_limit(max_bytes)

    case File.lstat(path) do
      {:error, :enoent} ->
        {:ok, %{}, 0, 0, 0}

      {:ok, %File.Stat{type: :regular, size: size}} when size <= limit ->
        with {:ok, bytes} <- File.read(path),
             {:ok, entries, seq, offset, count} <- decode_log(bytes, max_bytes),
             :ok <- Value.validate(snapshot(entries, seq), max_bytes: max_bytes),
             :ok <- repair_tail(path, size, offset),
             :ok <- FileIO.durability_barrier(path, Path.dirname(path)) do
          {:ok, entries, seq, offset, count}
        else
          _ -> {:error, :invalid_store_snapshot}
        end

      {:ok, _} ->
        {:error, :invalid_store_snapshot}

      {:error, reason} ->
        {:error, {:store_read_failed, reason}}
    end
  end

  defp decode_log(<<"SPSS1", digest::binary-size(32), bytes::binary>>, max) do
    with true <- :crypto.hash(:sha256, bytes) == digest,
         {:ok, snapshot} <- Value.decode(bytes, max_bytes: max),
         {:ok, entries, seq} <- restore_snapshot(snapshot) do
      {:ok, entries, seq, 0, 0}
    end
  end

  defp decode_log(<<@magic, frames::binary>>, max) do
    with {:ok, snapshot, rest} <- next_frame(frames, max),
         {:ok, entries, seq} <- restore_snapshot(snapshot) do
      replay(rest, max, entries, seq, 0, byte_size(@magic) + byte_size(frames) - byte_size(rest))
    end
  end

  defp decode_log(_, _), do: :invalid

  defp next_frame(<<"SPF1", size::32, check::32, body::binary>>, max)
       when size > 0 and size <= max and size + check == 0xFFFF_FFFF do
    case body do
      <<digest::binary-size(32), bytes::binary-size(^size), rest::binary>> ->
        with true <- :crypto.hash(:sha256, bytes) == digest,
             {:ok, value} <- Value.decode(bytes, max_bytes: max) do
          {:ok, value, rest}
        end

      _ ->
        :partial
    end
  end

  defp next_frame(<<"SPF1", size::32, rest::binary>> = tail, max) when byte_size(rest) < 4 do
    if size > 0 and size <= max and String.starts_with?(frame_prefix(size), tail),
      do: :partial,
      else: :invalid
  end

  defp next_frame(<<"SPF1", rest::binary>>, max) when byte_size(rest) < 4 do
    minimum = :binary.decode_unsigned(rest) * Integer.pow(256, 4 - byte_size(rest))
    if minimum <= max, do: :partial, else: :invalid
  end

  defp next_frame(tail, _) when tail in ["S", "SP", "SPF"], do: :partial
  defp next_frame(_, _), do: :invalid

  defp replay("", _, entries, seq, count, offset), do: {:ok, entries, seq, offset, count}

  defp replay(frames, max, entries, seq, count, offset) when count < @max_updates do
    case next_frame(frames, max) do
      {:ok, %{version: 2, entries: delta, sequence: next}, rest}
      when next === seq + 1 and map_size(delta) == 1 ->
        [{key, entry}] = Map.to_list(delta)

        if valid_delta?(entry, key, entries, next) do
          replay(
            rest,
            max,
            update_entry(entries, key, entry),
            next,
            count + 1,
            offset + byte_size(frames) - byte_size(rest)
          )
        else
          :invalid
        end

      :partial ->
        {:ok, entries, seq, offset, count}

      reason when reason in [false, :invalid] ->
        if torn_tail?(frames, offset, max, seq + 1),
          do: {:ok, entries, seq, offset, count},
          else: :invalid

      _ ->
        :invalid
    end
  end

  defp replay(_, _, _, _, _, _), do: :invalid

  # The file length may reach disk before the data. Infer the final frame's
  # length from EOF and require every surviving prefix byte to agree with it.
  defp torn_tail?(frames, offset, max, sequence) do
    size = byte_size(frames)
    payload = size - @frame_header
    boundary = @sector - rem(offset, @sector)

    if payload > overhead(sequence) and payload <= max do
      prefix = frame_prefix(payload)
      last = div(offset + size - @min_zero_run, @sector) * @sector - offset

      cond do
        # A partial first sector may have lost the entire append.
        :binary.first(frames) == 0 ->
          zeros?(frames, 0)

        # A sector boundary can split even the length or its complement.
        boundary < byte_size(prefix) and zeros?(frames, boundary) ->
          binary_part(frames, 0, boundary) == binary_part(prefix, 0, boundary)

        # A few zeros at the end can be legitimate sequence bytes.
        true ->
          last >= boundary and String.starts_with?(frames, prefix) and zeros?(frames, last)
      end
    else
      false
    end
  end

  defp zeros?(bytes, from) do
    length = byte_size(bytes) - from
    binary_part(bytes, from, length) == :binary.copy(<<0>>, length)
  end

  defp valid_delta?(nil, key, entries, _), do: Map.has_key?(entries, key)
  defp valid_delta?(%{revision: seq, value: _} = entry, _, _, seq), do: map_size(entry) == 2
  defp valid_delta?(_, _, _, _), do: false

  defp repair_tail(_, _, 0), do: :ok
  defp repair_tail(_, size, size), do: :ok

  defp repair_tail(path, _, offset) do
    with {:ok, io} <- :file.open(String.to_charlist(path), [:raw, :binary, :read, :write]) do
      result = with {:ok, ^offset} <- :file.position(io, offset), do: :file.truncate(io)
      close = :file.close(io)
      with :ok <- result, do: close
    end
  end

  defp restore_snapshot(%{version: 1, entries: entries}) do
    if valid_entries?(entries),
      do:
        {:ok, entries,
         Enum.max(Enum.map(entries, fn {_key, entry} -> entry.revision end), fn -> 0 end)},
      else: {:error, :invalid_store_snapshot}
  end

  defp restore_snapshot(%{version: 2, entries: entries, sequence: sequence})
       when is_integer(sequence) and sequence >= 0 do
    if valid_entries?(entries) and
         Enum.all?(entries, fn {_key, entry} -> entry.revision <= sequence end),
       do: {:ok, entries, sequence},
       else: {:error, :invalid_store_snapshot}
  end

  defp restore_snapshot(_), do: {:error, :invalid_store_snapshot}

  defp valid_entries?(entries) when is_map(entries) do
    Enum.all?(entries, fn
      {_key, %{revision: revision, value: _value} = entry}
      when is_integer(revision) and revision > 0 and map_size(entry) == 2 ->
        true

      _ ->
        false
    end)
  end

  defp valid_entries?(_), do: false

  defp write(path, bytes) do
    temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    frame = [@magic, frame(bytes)]

    result =
      with {:ok, io} <-
             :file.open(String.to_charlist(temporary), [:raw, :binary, :write, :exclusive]) do
        write_result = with :ok <- :file.write(io, frame), do: :file.sync(io)
        close_result = :file.close(io)

        with :ok <- write_result,
             :ok <- close_result,
             :ok <- File.rename(temporary, path) do
          FileIO.durability_barrier(path, Path.dirname(path))
        end
      end

    File.rm(temporary)
    result
  end
end
