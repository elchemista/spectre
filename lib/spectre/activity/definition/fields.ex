defmodule Spectre.Activity.Definition.Fields do
  @moduledoc false

  # Both runtime and canonical documents may carry string keys. Convert
  # only declared names and retain the original index for nested errors.
  @spec decode_entries([term()], (term() -> {:ok, term()} | {:error, term()}), atom()) ::
          {:ok, [term()]} | {:error, term()}
  def decode_entries(entries, decode, error) do
    entries
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, decoded} ->
      case decode.(entry) do
        {:ok, value} -> {:cont, {:ok, [value | decoded]}}
        {:error, reason} -> {:halt, {:error, {error, index, reason}}}
      end
    end)
    |> reverse_result()
  end

  @spec required(map(), atom()) :: {:ok, term()} | {:error, term()}
  def required(attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, nil} -> {:error, {:missing_runtime_activity_mount_field, key}}
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing_runtime_activity_mount_field, key}}
    end
  end

  @spec exact_keys(map(), [atom()], atom()) :: :ok | {:error, term()}
  def exact_keys(attrs, allowed, error) do
    case Map.keys(attrs) -- allowed do
      [] -> :ok
      unknown -> {:error, {error, Enum.sort_by(unknown, &inspect/1)}}
    end
  end

  @spec atomize_known_keys(map(), [atom()]) :: map()
  def atomize_known_keys(attrs, fields) do
    Enum.reduce(fields, attrs, fn key, normalized ->
      string = Atom.to_string(key)

      case Map.fetch(normalized, string) do
        {:ok, value} -> normalized |> Map.delete(string) |> Map.put_new(key, value)
        :error -> normalized
      end
    end)
  end

  @spec exact_named_keys?(map(), [atom()]) :: boolean()
  def exact_named_keys?(value, expected) do
    allowed = expected ++ Enum.map(expected, &Atom.to_string/1)

    Enum.all?(Map.keys(value), &(&1 in allowed)) and
      Enum.all?(expected, fn key ->
        Map.has_key?(value, key) != Map.has_key?(value, Atom.to_string(key))
      end)
  end

  @spec same_name?(term(), term()) :: boolean()
  def same_name?(left, right) when is_atom(left) and not is_nil(left),
    do: same_name?(Atom.to_string(left), right)

  def same_name?(left, right) when is_atom(right) and not is_nil(right),
    do: same_name?(left, Atom.to_string(right))

  def same_name?(left, right) when is_binary(left) and is_binary(right), do: left == right
  def same_name?(_left, _right), do: false

  @spec duplicate_by([term()], (term() -> term())) :: term() | nil
  def duplicate_by(values, key_fun) do
    values
    |> Enum.reduce_while(MapSet.new(), fn value, seen ->
      key = key_fun.(value)

      if MapSet.member?(seen, key),
        do: {:halt, key},
        else: {:cont, MapSet.put(seen, key)}
    end)
    |> case do
      %MapSet{} -> nil
      duplicate -> duplicate
    end
  end

  @spec get(map(), atom(), term()) :: term()
  def get(map, key, default \\ nil) when is_map(map),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))

  @spec reverse_result({:ok, [term()]} | {:error, term()}) ::
          {:ok, [term()]} | {:error, term()}
  def reverse_result({:ok, values}), do: {:ok, Enum.reverse(values)}
  def reverse_result({:error, _reason} = error), do: error

  @spec shape(term()) :: atom()
  def shape(value), do: Spectre.ValueShape.of(value, [:list, :map, :binary, :tuple])
end
