defmodule Spectre.Server.GAM.Managed.Balance do
  @moduledoc false
  alias ExGAM.Kernel.Meter

  # A snapshot can suppress an unnecessary prompt. Only admission can reserve.
  def preflight(_, %{meter_requests: requests}) when map_size(requests) == 0, do: :ok

  def preflight(scope, candidate) do
    with {:ok, accounts} <- accounts(scope, candidate.requested_mandate_ref),
         {:ok, _} <- Meter.plan_reservations(candidate.meter_requests, accounts) do
      :ok
    end
  end

  def read(scope, mandate, name) when is_binary(name) or is_atom(name) do
    with {:ok, accounts} <- accounts(scope, mandate),
         {:ok, account} <- Map.fetch(accounts, to_string(name)) do
      {:ok,
       Map.take(account, [
         :meter_ref,
         :ceiling,
         :available,
         :reserved,
         :suspended,
         :spent,
         :delegated
       ])}
    else
      :error -> {:error, :unknown_meter}
      error -> error
    end
  end

  def read(_, _, _), do: {:error, :invalid_meter}

  defp accounts(scope, mandate) do
    with {:ok, view} <- ExGAM.authority(scope) do
      case Enum.find(view.held_mandates, &(&1.mandate.ref == mandate)) do
        nil -> {:error, :unknown_mandate}
        held -> {:ok, held.meters}
      end
    end
  end
end
