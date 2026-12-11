defmodule Spectre.Server.GAM.Managed.Limits do
  @moduledoc false

  alias ExGAM.Consequence.Contract
  alias Spectre.Server.GAM.Managed.Material

  @keys [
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
  @spec configure(keyword(), map()) :: {:ok, keyword()} | {:error, atom()}
  def configure(opts, effects) do
    with {:ok, meters} <- normalize(Keyword.get(opts, :meters, %{})),
         true <- Enum.all?(effects, fn {_, entry} -> valid?(entry.settings, meters) end) do
      {:ok, Keyword.put(opts, :meters, meters)}
    else
      _ -> {:error, :invalid_managed_limits}
    end
  end

  defp normalize(map) when is_map(map) and not is_struct(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      if name?(key) and is_integer(value) and value >= 0 and not Map.has_key?(acc, to_string(key)),
        do: {:cont, {:ok, Map.put(acc, to_string(key), value)}},
        else: {:halt, :error}
    end)
  end

  defp normalize(_), do: :error

  defp valid?(settings, meters) do
    fields = Keyword.get(settings, :require_fields, %{})
    risk = Keyword.get(settings, :risk, "Application effect")

    is_binary(risk) and risk != "" and
      is_boolean(Keyword.get(settings, :reversible, false)) and
      positive?(Keyword.get(settings, :observation_window_ms, 30_000)) and
      is_map(fields) and not is_struct(fields) and Enum.all?(Map.keys(fields), &field_name?/1) and
      ExGAM.Canonical.Value.validate(fields) == :ok and valid_charge?(settings, meters)
  end

  defp valid_charge?(settings, meters) do
    case Keyword.fetch(settings, :meter) do
      :error ->
        Keyword.take(settings, [:amount, :max_amount, :activity_max_amount]) == []

      {:ok, name} ->
        name?(name) and Map.has_key?(meters, to_string(name)) and amount?(settings[:amount]) and
          positive?(Keyword.get(settings, :max_amount, 1)) and
          positive?(Keyword.get(settings, :activity_max_amount, 1))
    end
  end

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
    with true <-
           Enum.all?(Keyword.get(settings, :require_fields, %{}), fn {key, expected} ->
             field(args, key) === {:ok, expected}
           end) do
      requests(settings, args, context)
    else
      false -> {:error, :managed_condition_unsatisfied}
    end
  end

  # Reject ambiguous atom/string spellings. Only application configuration names fields.
  defp field(args, [key | tail]) do
    with {:ok, child} <- field(args, key) do
      if tail == [], do: {:ok, child}, else: field(child, tail)
    end
  end

  defp field(args, key) when is_map(args) and not is_struct(args) do
    case for({k, value} <- args, name?(k), to_string(k) == to_string(key), do: value) do
      [value] -> {:ok, value}
      _ -> :error
    end
  end

  defp field(_, _), do: :error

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
