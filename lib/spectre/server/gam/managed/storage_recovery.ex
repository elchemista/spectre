defmodule Spectre.Server.GAM.Managed.StorageRecovery do
  @moduledoc false

  alias ExGAM.Domain.Recovery.Policy, as: RecoveryPolicy
  alias Spectre.Server.GAM.Managed.{ActivityOwner, Bootstrap, Diagnostics}
  alias Spectre.Server.Session

  @retained_keys [
    :workers,
    :closing,
    :close_waiters,
    :owner_monitor,
    :host_monitor,
    :attachment_confirmed,
    :pending_attachment,
    :bootstrap_monitor,
    :reset_token,
    :activity_control,
    :activity_table,
    :activity_owner
  ]

  @spec checkpoint(map()) :: {module(), term(), {:managed_agent, binary()}}
  def checkpoint(state) do
    {module, reference} = state.journal
    {module, reference, {:managed_agent, state.refs.domain}}
  end

  # Defer replacement while a reset holds the gates. The owner drains
  # existing checkouts before calling recover/2.
  @spec schedule(map(), :memory | :retry, non_neg_integer()) :: map()
  def schedule(%{reset_token: token} = state, decision, delay)
      when not is_nil(token),
      do: Map.put_new(state, :reset_storage_recovery, {decision, delay})

  def schedule(state, decision, delay) do
    if Map.has_key?(state, :storage_recovery) do
      state
    else
      token = make_ref()
      Process.send_after(self(), {:recover_storage, token}, delay)
      Map.put(state, :storage_recovery, {token, decision})
    end
  end

  @spec recover(map(), :memory | :retry) :: {:noreply, map()}
  def recover(%{ephemeral: true} = state, :retry) do
    {:noreply, Map.delete(state, :storage_recovery)}
  end

  def recover(state, decision) do
    state = ActivityOwner.replace_storage(state)
    {options, retained} = recovery_resources(state, decision)

    case Bootstrap.open(options, self()) do
      {:ok, recovered} ->
        recovered = %{recovered | owned: recovered.owned ++ retained}
        notify_runtime(state, recovered, decision)

        next =
          recovered
          |> Map.merge(Map.take(state, @retained_keys))
          |> restore_diagnostics(state)

        {:noreply, next}

      {:error, reason} ->
        next =
          state
          |> Map.delete(:storage_recovery)
          |> Map.put(:storage_unavailable, reason)
          |> Map.merge(%{domain: nil, gate: nil, owned: retained, options: options})

        {:noreply, retry_after_failure(next, state.options, decision, reason)}
    end
  end

  defp notify_runtime(state, recovered, decision) do
    send(
      state.options[:runtime],
      {Spectre.Server.Runtime, state.options[:runtime_control], :gam_storage_recovered,
       %{
         checkpoint: recovered_checkpoint(decision, recovered),
         previous_domain: state.refs.domain,
         domain: recovered.refs.domain,
         activity_generation: state[:activity_owner] && elem(state.activity_owner, 1)
       }}
    )
  end

  defp retry_after_failure(state, options, decision, reason) do
    incident = %{
      domain_ref: state.refs.domain,
      phase: :runtime,
      reason: reason,
      last_verified: nil
    }

    timeout = Keyword.get(options, :recovery_timeout, 5_000)

    case RecoveryPolicy.recover(options[:recovery_policy], incident, timeout) do
      :memory when decision != :memory -> schedule(state, :memory, 0)
      {:retry, delay} -> schedule(state, :retry, delay)
      _ when decision == :retry -> schedule(state, :retry, 1_000)
      _ -> state
    end
  end

  defp recovery_resources(state, :memory) do
    close_resources(state)
    {:ok, _candidate, options} = Session.prepare(state.session, :memory)
    {options, []}
  end

  defp recovery_resources(state, :retry) do
    # A local coordination Store belongs to the running Server, including its
    # Activity checkpoints. Keep that owner while replacing the Domain resources.
    journal = unwrap_journal(state.journal)
    {_, pid} = journal
    retained = Enum.filter(state.owned, &(&1 == pid))
    close_resources(%{state | owned: state.owned -- retained})

    options =
      state.options |> Keyword.put(:store, journal) |> Keyword.put(:session, state.session)

    {options, retained}
  end

  defp unwrap_journal({Spectre.Server.Store.Payload, %{store: store}}), do: store
  defp unwrap_journal(store), do: store

  defp recovered_checkpoint(:memory, state), do: checkpoint(state)
  defp recovered_checkpoint(:retry, _state), do: nil

  defp restore_diagnostics(next, previous) do
    if Map.get(previous, :diagnostics_registered),
      do: elem(Diagnostics.subscribe(next), 1),
      else: next
  end

  @spec close_resources(map()) :: :ok
  def close_resources(state) do
    Diagnostics.stop_reads(state)
    Bootstrap.close_resources(state)
    :ok
  end
end
