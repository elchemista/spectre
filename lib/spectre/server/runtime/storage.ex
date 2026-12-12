defmodule Spectre.Server.Runtime.Storage do
  @moduledoc false

  # Rebinds the checkpoint and fences commands from the previous Domain.
  # Only an explicit recovery policy can allow fallback to volatile storage.
  alias Spectre.Server.{ActivityMounts, Checkpoint, Runtime}
  alias Spectre.Server.GAM.Managed
  alias Spectre.Server.Runtime.{Notifications, Outbox}

  def rebind(state, recovery) do
    case state.opts[:checkpoint_domain] do
      {_, current} when current == recovery.domain and not is_nil(recovery.checkpoint) -> state
      _ -> rebind_storage(state, recovery)
    end
  end

  defp rebind_storage(state, recovery) do
    state = rebind_checkpoint(state, recovery)
    Notifications.emit(state, {:storage_recovered, Map.drop(recovery, [:checkpoint])})
    Checkpoint.save(state)
  end

  defp rebind_checkpoint(state, %{checkpoint: checkpoint}) when checkpoint in [nil, false],
    do: state

  defp rebind_checkpoint(state, %{previous_domain: previous} = recovery) do
    Enum.each(state.activity_mount_current, fn {_activity_mount, pid} ->
      send(pid, {Runtime, :activity_mount_storage_recovered, self(), state.control, recovery})
    end)

    pending =
      Map.new(state.pending, fn {id, %{kind: kind} = item} ->
        {id, if(kind == :consent, do: %{item | status: :uncertain}, else: item)}
      end)

    foreground =
      case Map.get(state.pending, state.foreground) do
        %{kind: :consent} -> nil
        _ -> state.foreground
      end

    %{
      state
      | opts: recovered_options(state.opts, recovery),
        checkpoint_revision: nil,
        outbox: Map.new(state.outbox, &block_previous_domain(&1, previous)),
        pending: pending,
        foreground: foreground
    }
  end

  defp recovered_options(opts, recovery) do
    {owner, _previous} = Keyword.fetch!(opts, :checkpoint_domain)

    opts
    |> Keyword.put(:checkpoint, recovery.checkpoint)
    |> Keyword.put(:checkpoint_domain, {owner, recovery.domain})
  end

  defp block_previous_domain({id, entry}, domain) do
    if Map.has_key?(entry, :lifecycle) or Outbox.governed?(entry.command.kind),
      do: {id, Map.put(entry, :blocked_by, {:domain_reset, domain})},
      else: {id, entry}
  end

  def decision(state, phase, reason) do
    config =
      case Keyword.get(state.opts, :gam, []) do
        config when is_list(config) -> config
        _ -> []
      end

    case ExGAM.Domain.Recovery.Policy.normalize(config[:recovery_policy]) do
      {:ok, policy} ->
        ExGAM.Domain.Recovery.Policy.recover(
          policy,
          %{domain_ref: config[:domain], phase: phase, reason: reason, last_verified: nil},
          Keyword.get(config, :recovery_timeout, 5_000)
        )

      _ ->
        :wait
    end
  end

  @doc false
  def checkpoint_failed(state, reason) do
    case changed_checkpoint(state) do
      {:ok, recovery} -> {:ok, rebind(state, recovery)}
      :unchanged -> checkpoint_unavailable(state, reason)
    end
  end

  defp changed_checkpoint(state) do
    with {owner, previous} <- state.opts[:checkpoint_domain],
         {:ok, domain, checkpoint} <- Managed.checkpoint_binding(owner),
         true <- domain != previous do
      checkpoint = activity_mount_checkpoint(state.opts[:activity_mount], checkpoint)
      {:ok, %{previous_domain: previous, domain: domain, checkpoint: checkpoint}}
    else
      _ -> :unchanged
    end
  catch
    :exit, _ -> :unchanged
  end

  defp activity_mount_checkpoint(nil, checkpoint), do: checkpoint

  defp activity_mount_checkpoint(activity_mount, checkpoint),
    do: ActivityMounts.checkpoint(checkpoint, activity_mount.id)

  defp checkpoint_unavailable(state, reason) do
    if state.managed_owner && decision(state, :runtime, {:checkpoint, reason}) == :memory do
      :ok = Managed.recover_storage(state.managed_owner, :memory)
      Notifications.emit(state, {:storage_unavailable, :checkpoint})
      {:ok, %{state | opts: Keyword.put(state.opts, :checkpoint, nil), checkpoint_revision: nil}}
    else
      {:error, reason}
    end
  end
end
