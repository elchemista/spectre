defmodule Spectre.Canonical.BinaryIndex do
  @moduledoc false

  # The same v1 tags as Spectre.Canonical.Value. This specialization only
  # handles a binary-keyed membership map and its exact permutation of keys.
  @tag_map 0x22
  @tag_list 0x20
  @tag_binary 0x12
  @tag_true 0x02

  @index_limit 16_384
  @index_bytes 1_048_576

  @opaque t :: %{
            set: map(),
            order: [binary()],
            index: binary(),
            ids: binary(),
            groups: [{pos_integer(), pos_integer()}]
          }

  @spec prepare(term(), term(), t() | nil) :: t() | nil
  def prepare(set, order, %{set: set, order: order} = cache), do: cache

  def prepare(set, order, cache) when map_size(set) in 128..@index_limit do
    advance_index(set, order, cache) || build_index(set, order)
  end

  def prepare(_, _, _), do: nil

  def fields(nil, _, _), do: %{}

  def fields(cache, set_key, order_key) do
    count = map_size(cache.set)
    %{set_key => {count, cache.index}, order_key => {count, cache.ids}}
  end

  # Verify the single append or rotation against both input fields. Refreshes,
  # resizes and skipped revisions can always fall back to a complete rebuild.
  defp advance_index(set, order, %{groups: groups} = old) do
    count = map_size(set)
    prev = map_size(old.set)

    with true <- count in [prev, prev + 1],
         {expired, prefix} =
           if(count == prev, do: {hd(old.order), tl(old.order)}, else: {nil, old.order}),
         id when is_binary(id) <- appended_id(prefix, order),
         skip = if(expired, do: byte_size(expired) + 5, else: 0),
         true <- byte_size(old.ids) - skip + byte_size(id) <= @index_bytes,
         true <- Map.put(Map.delete(old.set, expired), id, true) === set do
      <<_::40, _::binary-size(^skip), retained::binary>> = old.ids
      ids = <<@tag_list, count::32, retained::binary, @tag_binary, byte_size(id)::32, id::binary>>
      {index, groups} = update_entries(old.index, groups, expired, id, count)
      %{old | set: set, order: order, index: index, ids: ids, groups: groups}
    else
      _ -> nil
    end
  end

  defp advance_index(_, _, _), do: nil

  defp appended_id([id | rest], [id | tail]), do: appended_id(rest, tail)
  defp appended_id([], [id]), do: id
  defp appended_id(_, _), do: nil

  # Canonical binary keys sort by their big-endian length first. Keep only
  # {encoded row size, count} per length, then binary search within that run.
  # Both offsets refer to the old binary, even when the row sizes differ.
  defp update_entries(<<_::40, entries::binary>>, groups, expired, id, count) do
    row = encode_row(id)
    insert = position(entries, row, groups, 0)
    size = byte_size(row)

    {parts, groups} =
      if expired do
        key = encode_row(expired)
        remove = position(entries, key, groups, 0)
        old_size = byte_size(key)
        {rotate(entries, row, insert, remove, old_size), resize(groups, old_size, size)}
      else
        <<left::binary-size(^insert), right::binary>> = entries
        {[left, row, right], change(groups, size, 1)}
      end

    {IO.iodata_to_binary([<<@tag_map, count::32>>, parts]), groups}
  end

  defp encode_row(id), do: <<@tag_binary, byte_size(id)::32, id::binary, @tag_true>>

  defp resize(groups, size, size), do: groups
  defp resize(groups, old, new), do: groups |> change(old, -1) |> change(new, 1)

  defp change([{size, 1} | rest], size, -1), do: rest
  defp change([{size, n} | rest], size, delta), do: [{size, n + delta} | rest]

  defp change([{width, n} | rest], size, delta) when width < size,
    do: [{width, n} | change(rest, size, delta)]

  defp change(groups, size, 1), do: [{size, 1} | groups]

  defp rotate(entries, row, insert, remove, size) when insert <= remove do
    middle = remove - insert

    <<left::binary-size(^insert), kept::binary-size(^middle), _::binary-size(^size),
      right::binary>> = entries

    [left, row, kept, right]
  end

  defp rotate(entries, row, insert, remove, size) do
    middle = insert - remove - size

    <<left::binary-size(^remove), _::binary-size(^size), kept::binary-size(^middle),
      right::binary>> = entries

    [left, kept, row, right]
  end

  defp position(bytes, row, [{size, n} | rest], offset) when size < byte_size(row),
    do: position(bytes, row, rest, offset + size * n)

  defp position(bytes, row, [{size, n} | _], offset) when size == byte_size(row),
    do: lower_bound(bytes, row, offset, 0, n)

  defp position(_, _, _, offset), do: offset

  defp lower_bound(_, row, offset, i, i), do: offset + i * byte_size(row)

  defp lower_bound(bytes, row, offset, lo, hi) do
    mid = div(lo + hi, 2)

    if binary_part(bytes, offset + mid * byte_size(row), byte_size(row)) < row,
      do: lower_bound(bytes, row, offset, mid + 1, hi),
      else: lower_bound(bytes, row, offset, lo, mid)
  end

  defp build_index(set, order) do
    count = map_size(set)

    with {:ok, keys} <- binary_keys(order, set, count, @index_bytes, []),
         sorted = :lists.usort(keys),
         true <- length(sorted) == count do
      index = IO.iodata_to_binary([<<@tag_map, count::32>>, Enum.map(sorted, &[&1, @tag_true])])
      ids = IO.iodata_to_binary([<<@tag_list, count::32>>, keys])
      groups = sorted |> Enum.frequencies_by(&(byte_size(&1) + 1)) |> Enum.sort()
      %{set: set, order: order, index: index, ids: ids, groups: groups}
    else
      _ -> nil
    end
  end

  defp binary_keys([], _, 0, _, keys), do: {:ok, Enum.reverse(keys)}

  defp binary_keys([id | rest], set, left, budget, keys)
       when left > 0 and is_binary(id) and :erlang.map_get(id, set) == true and
              byte_size(id) + 5 <= budget do
    key = <<@tag_binary, byte_size(id)::32, id::binary>>
    binary_keys(rest, set, left - 1, budget - byte_size(key), [key | keys])
  end

  defp binary_keys(_, _, _, _, _), do: :fallback
end
