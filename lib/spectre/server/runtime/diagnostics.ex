defmodule Spectre.Server.Runtime.Diagnostics do
  @moduledoc false

  # Combines local and mounted diagnostics and handles unavailable sources.
  alias Spectre.Server.{ActivityMounts, Runtime}
  alias Spectre.Server.Diagnostics, as: ServerDiagnostics
  alias Spectre.Server.Runtime.Workers

  @spec managed_call_safe(map(), atom(), list()) :: term()
  def managed_call_safe(state, function, args) do
    Workers.managed_call(state, function, args)
  catch
    :exit, _ -> {:error, :diagnostic_source_unavailable}
  end

  @spec subscribe(map(), pid()) :: :ok
  def subscribe(state, pid) do
    send(pid, {Runtime, :diagnostics_subscribe, self(), state.control})
    :ok
  end

  @spec read(map(), term(), term()) :: {:ok, map()} | {:error, term()}
  def read(state, mode, opts) do
    with true <- is_list(opts) and Keyword.keyword?(opts),
         true <- Enum.all?(Keyword.keys(opts), &(&1 in [:activity_mount, :limit, :cursor])),
         true <- mode != :operational or not Keyword.has_key?(opts, :cursor),
         true <- length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))),
         {:ok, snapshot} <- diagnostic_snapshot(state, mode, opts) do
      diagnostic_correlate(state, mode, opts, snapshot)
    else
      false -> {:error, :invalid_diagnostic_options}
      {:error, _} = error -> error
    end
  catch
    :exit, _ -> {:error, :diagnostic_source_unavailable}
  end

  @spec diagnostic_snapshot(map(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  defp diagnostic_snapshot(state, mode, opts) do
    local_opts = Keyword.take(opts, [:limit])

    case Keyword.get(opts, :activity_mount) do
      nil ->
        diagnostic_local(state, mode, local_opts)

      activity_mount ->
        with {:ok, pid} <- ActivityMounts.lookup(state.activity_mount_supervisor, activity_mount),
             do: GenServer.call(pid, {Runtime, :diagnostics, mode, local_opts})
    end
  end

  @spec diagnostic_local(map(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  defp diagnostic_local(state, :operational, opts),
    do: ServerDiagnostics.read(state, opts)

  defp diagnostic_local(state, {:trace, interaction}, opts),
    do: ServerDiagnostics.read_trace(state, interaction, opts)

  defp diagnostic_local(_, _, _), do: {:error, :invalid_diagnostic_query}

  @spec diagnostic_correlate(map(), term(), keyword(), map()) :: {:ok, map()} | {:error, term()}
  defp diagnostic_correlate(state, {:trace, interaction}, opts, snapshot) do
    if Keyword.has_key?(state.opts, :activity_mount) do
      {:ok, snapshot}
    else
      gam_opts = opts |> Keyword.take([:limit, :cursor]) |> Keyword.put(:interaction, interaction)

      case managed_call_safe(state, :diagnostics, [gam_opts, state.consumer]) do
        {:ok, gam} ->
          {:ok, Map.put(snapshot, :gam, gam)}

        {:error, :managed_gam_not_configured} ->
          coverage =
            Map.put(snapshot.coverage, :gam, %{
              available: false,
              reason: :managed_gam_not_configured
            })

          {:ok, snapshot |> Map.put(:gam, nil) |> Map.put(:coverage, coverage)}

        {:error, _} = error ->
          error
      end
    end
  end

  defp diagnostic_correlate(_, _, _, snapshot), do: {:ok, snapshot}
end
