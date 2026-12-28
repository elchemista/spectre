defmodule Spectre.Server.GAM.Managed.Limits do
  @moduledoc false

  alias ExGAM.Canonical.Value
  alias ExGAM.Consequence.Contract
  alias Spectre.Server.GAM.Managed.Material

  @keys [
    :idempotency_key,
    :activities,
    :meter,
    :amount,
    :max_amount,
    :activity_max_amount,
    :require_fields,
    :risk,
    :reversible,
    :observation_window_ms
  ]

  @spec keys() :: [atom()]
  def keys, do: @keys

  # Normalize once, before deriving the durable authority fingerprint.
  @spec configure(keyword(), map()) :: {:ok, keyword()} | {:error, term()}
  def configure(opts, effects) do
    with {:ok, meters} <- normalize(Keyword.get(opts, :meters, %{})),
         :ok <- validate_operations(effects, meters) do
      {:ok, Keyword.put(opts, :meters, meters)}
    end
  end

  defp invalid(path, reason),
    do: {:error, {:invalid_managed_limits, %{path: [:gam | path], reason: reason}}}

  defp normalize(map) when is_map(map) and not is_struct(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      cond do
        not name?(key) ->
          {:halt, invalid([:meters], :invalid_name)}

        not (is_integer(value) and value >= 0) ->
          {:halt, invalid([:meters, key], :expected_nonnegative_integer)}

        Map.has_key?(acc, to_string(key)) ->
          {:halt, invalid([:meters, key], :duplicate_meter)}

        true ->
          {:cont, {:ok, Map.put(acc, to_string(key), value)}}
      end
    end)
  end

  defp normalize(_), do: invalid([:meters], :expected_map)

  defp validate_operations(effects, meters) do
    Enum.reduce_while(effects, :ok, fn {operation, entry}, :ok ->
      case Enum.find_value(entry.settings, &problem(&1, entry.settings, meters)) ||
             missing_amount(entry.settings) do
        nil -> {:cont, :ok}
        {field, reason} -> {:halt, invalid([:operations, operation, field], reason)}
      end
    end)
  end

  defp missing_amount(settings) do
    if Keyword.has_key?(settings, :meter) and not Keyword.has_key?(settings, :amount),
      do: {:amount, :required}
  end

  defp problem({key, value}, settings, _)
       when key in [:amount, :max_amount, :activity_max_amount] do
    cond do
      not Keyword.has_key?(settings, :meter) -> {key, :meter_required}
      key == :amount -> unless amount?(value), do: {key, :invalid_amount}
      true -> unless positive?(value), do: {key, :expected_positive_integer}
    end
  end

  defp problem({:meter, name}, _, meters) do
    unless name?(name) and Map.has_key?(meters, to_string(name)), do: {:meter, :unknown_meter}
  end

  defp problem({:require_fields, fields}, _, _) do
    unless is_map(fields) and not is_struct(fields) and
             Enum.all?(Map.keys(fields), &field_name?/1) and
             Value.validate(fields) == :ok,
           do: {:require_fields, :invalid_field_map}
  end

  defp problem({:idempotency_key, {:field, field}}, _, _) do
    unless field_name?(field), do: {:idempotency_key, :invalid_field}
  end

  defp problem({:idempotency_key, _}, _, _), do: {:idempotency_key, :expected_field}

  defp problem({:activities, modules}, _, _) do
    unless is_list(modules) and Enum.all?(modules, &(is_atom(&1) and name?(&1))),
      do: {:activities, :expected_module_list}
  end

  defp problem({:risk, v}, _, _),
    do: unless(is_binary(v) and v != "", do: {:risk, :expected_text})

  defp problem({:reversible, v}, _, _),
    do: unless(is_boolean(v), do: {:reversible, :expected_boolean})

  defp problem({:observation_window_ms, v}, _, _),
    do: unless(positive?(v), do: {:observation_window_ms, :expected_positive_integer})

  defp problem(_, _, _), do: nil

  defp name?(key),
    do: (is_atom(key) and key not in [nil, true, false]) or (is_binary(key) and key != "")

  defp positive?(n), do: is_integer(n) and n > 0
  defp field_name?([_ | _] = keys), do: Enum.all?(keys, &name?/1)
  defp field_name?(key), do: name?(key)

  defp amount?({:field, key}), do: field_name?(key)
  defp amount?(n), do: positive?(n)

  @spec row(ExGAM.Row.t(), keyword()) :: ExGAM.Row.t()
  def row(row, settings), do: %{row | spend: Keyword.has_key?(settings, :meter)}

  @spec contract(Contract.t(), keyword()) :: Contract.t()
  def contract(contract, settings) do
    if Keyword.has_key?(settings, :meter) do
      {:ok, bound} =
        Contract.new(%{shape: Map.put(contract.shape, "meter_requests", "meter_requests")})

      bound
    else
      contract
    end
  end

  @spec charge(keyword(), map(), map()) :: {:ok, map(), non_neg_integer()} | {:error, atom()}
  def charge(settings, args, context) do
    required = Keyword.get(settings, :require_fields, %{})

    if Enum.all?(required, fn {key, expected} -> field(args, key) === {:ok, expected} end) do
      requests(settings, args, context)
    else
      {:error, :managed_condition_unsatisfied}
    end
  end

  # Reject ambiguous atom/string spellings. Only application configuration names fields.
  def field(args, [key | tail]) do
    with {:ok, child} <- field(args, key) do
      if tail == [], do: {:ok, child}, else: field(child, tail)
    end
  end

  def field(args, key) when is_map(args) and not is_struct(args) do
    case for({k, value} <- args, name?(k), to_string(k) == to_string(key), do: value) do
      [value] -> {:ok, value}
      _ -> :error
    end
  end

  def field(_, _), do: :error

  defp requests(settings, args, context) do
    with {:ok, meter} <- Keyword.fetch(settings, :meter),
         {:ok, n} <- amount(settings[:amount], args),
         true <- positive?(n),
         :ok <- check_cap(settings, n, context) do
      {:ok, %{to_string(meter) => n}, n}
    else
      :error -> {:ok, %{}, 0}
      false -> {:error, :invalid_meter_amount}
      {:error, _} = error -> error
    end
  end

  defp amount({:field, key}, args) do
    case field(args, key) do
      :error -> {:error, :invalid_meter_amount}
      found -> found
    end
  end

  defp amount(n, _args), do: {:ok, n}

  defp check_cap(settings, n, context) do
    activity? = not is_nil(context[:activity] || context[:activity_mount])
    cap = Keyword.get(settings, :max_amount, n)

    limit =
      if activity?, do: min(cap, Keyword.get(settings, :activity_max_amount, cap)), else: cap

    if n <= limit, do: :ok, else: {:error, :managed_amount_exceeded}
  end

  @spec bind(map(), map()) :: map()
  def bind(consequence, requests) when map_size(requests) == 0, do: consequence
  def bind(consequence, requests), do: Map.put(consequence, "meter_requests", requests)

  @spec render(binary(), ExGAM.Candidate.t()) :: binary()
  def render(rendered, candidate) do
    if candidate.meter_requests == %{} and candidate.consent["risk"] == "Application effect" and
         candidate.consent["reversibility"] == false do
      rendered
    else
      rendered <>
        "\n" <>
        Material.render(%{
          "meter_requests" => candidate.meter_requests,
          "risk" => candidate.consent["risk"],
          "reversible" => candidate.consent["reversibility"]
        })
    end
  end
end
