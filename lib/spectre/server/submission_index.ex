defmodule Spectre.Server.SubmissionIndex do
  @moduledoc false

  alias ExGAM.Canonical.Value
  alias Spectre.Server.Checkpoint

  # Keep the original map for small checkpoints. Older entries move to immutable
  # pages. Only a short search hint stays in the root per archived key. A match
  # is always verified against both complete SHA-256 digests, never the hint.
  @page_size 64
  @row_bytes 100
  @hint_bytes 8

  def valid_window?(opts) do
    case window(opts) do
      :infinity -> true
      n -> is_integer(n) and n > 0
    end
  end

  defp window(opts), do: Keyword.get(opts, :submission_hot_keys, 1_000)

  def count({:submission_pages, recent, pages}) do
    Enum.reduce(pages, map_size(recent), fn {hints, _}, n ->
      n + div(byte_size(hints), @hint_bytes)
    end)
  end

  def count(entries), do: map_size(entries)

  def valid?({:submission_pages, recent, pages}) when is_list(pages) and pages != [] do
    valid_map?(recent) and Enum.all?(pages, &valid_page?/1)
  end

  def valid?(entries), do: valid_map?(entries)

  defp valid_map?(entries) when is_map(entries) do
    Enum.all?(entries, fn
      {key, %{id: id, fingerprint: fingerprint}} ->
        valid_key?(key) and is_binary(id) and id != "" and
          is_binary(fingerprint) and byte_size(fingerprint) == 64

      _ ->
        false
    end)
  end

  defp valid_map?(_), do: false
  defp valid_key?({:operation, <<_::binary-size(64)>>}), do: true
  defp valid_key?(key), do: is_binary(key) and byte_size(key) in 1..256

  defp valid_page?({hints, location})
       when is_binary(hints) and byte_size(hints) in 8..512 and rem(byte_size(hints), 8) == 0 do
    case location do
      {:stored, <<_::binary-size(32)>>} -> true
      {:inline, bytes} when is_binary(bytes) -> valid_rows?(hints, bytes)
      _ -> false
    end
  end

  defp valid_page?(_), do: false

  def lookup(%{external_submissions: {:submission_pages, recent, pages}} = state, key) do
    case Map.fetch(recent, key) do
      {:ok, entry} -> entry
      :error -> search(pages, digest(key), state)
    end
  end

  def lookup(state, key), do: Map.get(state.external_submissions, key)

  defp search(pages, hash, state) do
    hint = binary_part(hash, 0, @hint_bytes)

    Enum.find_value(pages, fn {hints, location} ->
      if :binary.match(hints, hint) != :nomatch, do: search_page(state, location, hints, hash)
    end)
  end

  defp search_page(state, location, hints, hash) do
    with {:ok, rows} <- read(state, location),
         true <- valid_rows?(hints, rows) do
      find(rows, hash)
    else
      _ -> {:error, :submission_index_unavailable}
    end
  end

  defp find(<<>>, _), do: nil

  defp find(
         <<hash::binary-size(32), fingerprint::binary-size(32), id::binary-size(36), _::binary>>,
         hash
       ),
       do: %{id: :binary.copy(id), fingerprint: Base.encode16(fingerprint, case: :lower)}

  defp find(<<_::binary-size(@row_bytes), rest::binary>>, hash), do: find(rest, hash)

  defp read(_, {:inline, bytes}), do: {:ok, bytes}

  defp read(state, {:stored, digest}) do
    with %{adapter: mod, store: store} <- Checkpoint.coordination_reference(state),
         {:ok, %{value: bytes}} when is_binary(bytes) <-
           mod.fetch(store, {:submission_page, digest}),
         ^digest <- :crypto.hash(:sha256, bytes) do
      {:ok, bytes}
    else
      _ -> {:error, :submission_index_unavailable}
    end
  end

  def remember(state, nil, _, _), do: {:ok, state.external_submissions}

  def remember(state, key, fingerprint, id) do
    {recent, pages} =
      case state.external_submissions do
        {:submission_pages, entries, pages} -> {entries, pages}
        entries -> {entries, []}
      end

    max = window(state.opts)

    case rotate(state, recent, pages, max) do
      {:ok, kept, pages} ->
        recent = Map.put(kept, key, %{id: id, fingerprint: fingerprint})
        if pages == [], do: {:ok, recent}, else: {:ok, {:submission_pages, recent, pages}}

      error ->
        error
    end
  end

  # A staged command has not yet been acknowledged or rotated into a page.
  # Only discard its own row if another proposal won the Domain claim.
  def discard({:submission_pages, recent, pages}, key, id),
    do: {:submission_pages, discard(recent, key, id), pages}

  def discard(entries, key, id) do
    case Map.get(entries, key) do
      %{id: ^id} -> Map.delete(entries, key)
      _ -> entries
    end
  end

  # Write only previously checkpointed keys. A failed CAS leaves an unreferenced
  # immutable page, never a claim for a submission that was not acquired.
  defp rotate(_, recent, pages, :infinity), do: {:ok, recent, pages}

  defp rotate(state, recent, pages, max) do
    size = min(max, @page_size)

    if map_size(recent) >= max + size - 1 do
      oldest = recent |> Enum.sort_by(fn {_, value} -> value.id end) |> Enum.take(size)

      with {:ok, bytes} <- pack(oldest),
           {:ok, location} <- persist(state, bytes) do
        {:ok, Map.drop(recent, Enum.map(oldest, &elem(&1, 0))),
         [{hints(bytes), location} | pages]}
      end
    else
      {:ok, recent, pages}
    end
  end

  defp digest(key), do: :crypto.hash(:sha256, Value.encode!(key))

  defp pack(entries) do
    rows =
      for {key, %{fingerprint: fp, id: id}} <- entries,
          byte_size(id) == 36,
          {:ok, bytes} <- [Base.decode16(fp, case: :lower)],
          into: <<>> do
        <<digest(key)::binary, bytes::binary, id::binary>>
      end

    if byte_size(rows) == length(entries) * @row_bytes,
      do: {:ok, rows},
      else: {:error, :invalid_checkpoint_submissions}
  end

  defp hints(rows) do
    for <<hint::binary-size(@hint_bytes), _::binary-size(@row_bytes - @hint_bytes) <- rows>>,
      into: <<>>,
      do: hint
  end

  defp valid_rows?(hints, rows) do
    byte_size(rows) == div(byte_size(hints), @hint_bytes) * @row_bytes and hints(rows) == hints
  end

  defp persist(state, bytes) do
    # Detached checkpoints must keep their protection boundary. A volatile root
    # can also keep the packed bytes directly, without another store process.
    case {state.opts[:payload_store], Checkpoint.coordination_reference(state)} do
      {nil, %{adapter: mod, store: store}} ->
        store_page(state, mod, store, bytes)

      _ ->
        {:ok, {:inline, bytes}}
    end
  end

  defp store_page(state, mod, store, bytes) do
    digest = :crypto.hash(:sha256, bytes)
    location = {:stored, digest}

    case mod.put_new(store, {:submission_page, digest}, bytes) do
      {:ok, _} ->
        {:ok, location}

      {:error, :exists} ->
        with {:ok, ^bytes} <- read(state, location), do: {:ok, location}

      {:error, _} = error ->
        error
    end
  end
end
