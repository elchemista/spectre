defmodule Spectre.Server.Activities.Effects do
  @moduledoc false

  alias Spectre.Server.Activities.{Entries, Events, Session}
  alias Spectre.Server.{Checkpoint, Delivery, TaskSupervisor}

  # A child may stop before its governed workers report. Keep the checkpoint
  # until the owner knows whether any operation still needs reconciliation.

  @spec classify(term()) :: {:governed, map()} | :unknown | :no_effect
  def classify({:governed, %{act: act}} = result) when not is_nil(act), do: result

  def classify({:governed, %{proposal: %{fallback: %{result: fallback}} = proposal}})
      when not is_nil(fallback.act),
      do: {:governed, Map.put(Map.from_struct(fallback), :proposal, proposal)}

  def classify({:error, reason})
      when reason in [
             :ambiguous_commit_unresolved,
             :admission_not_recovered,
             :invalid_outcome_record_response,
             :recorded_outcome_mismatch
           ],
      do: :unknown

  def classify({:error, {reason, _}})
      when reason in [
             :invalid_recorded_outcome,
             :outcome_record_failed,
             :outcome_record_boundary_failure
           ],
      do: :unknown

  def classify(_result), do: :no_effect

  @spec track(map(), String.t(), String.t(), pid(), reference()) :: map()
  def track(state, ref, id, worker, control) do
    case state.entries[ref] do
      nil ->
        state

      entry ->
        work = %{
          ref: ref,
          id: id,
          identity: Entries.public(ref, entry),
          control: control,
          monitor: Process.monitor(worker)
        }

        Session.record(state, {{:worker, worker}, work})
        put_in(state.effect_workers[worker], work)
    end
  end

  @spec settle(map(), pid(), map(), term()) :: map()
  def settle(state, worker, work, result) do
    Process.demonitor(work.monitor, [:flush])
    state = %{state | effect_workers: Map.delete(state.effect_workers, worker)}
    state = record_effect(state, work, result)
    Session.erase(state, {:worker, worker})
    retire_settled_checkpoint(state, work.ref)
  end

  defp record_effect(state, work, {:governed, data} = result) do
    id = "activity-effect:" <> Delivery.result_key(result, work.id)

    confirmed? = match?(%{status: status} when status != :ambiguous, data.outcome)
    state = if confirmed?, do: resolve_effect(state, work), else: retain_effect(state, work)
    emit_effect(state, work, id, result)
  end

  defp record_effect(state, work, :unknown) do
    state
    |> retain_effect(work)
    |> emit_effect(
      work,
      unknown_id(work.id),
      {:governed_unknown, %{command_id: work.id}}
    )
  end

  defp record_effect(state, _work, :no_effect), do: state

  @spec unknown_id(String.t()) :: String.t()
  def unknown_id(id), do: "activity-unknown:" <> id

  defp emit_effect(state, work, id, result) do
    identity =
      if entry = state.entries[work.ref], do: Entries.public(work.ref, entry), else: work.identity

    Events.enqueue(state, id, identity, {:effect, result})
  end

  defp retain_effect(state, work) do
    ids = Map.get(state.unconfirmed_effects, work.ref, MapSet.new()) |> MapSet.put(work.id)
    Session.record(state, {{:unconfirmed, work.ref}, ids})
    put_in(state.unconfirmed_effects[work.ref], ids)
  end

  defp resolve_effect(state, work) do
    remaining =
      Map.get(state.unconfirmed_effects, work.ref, MapSet.new()) |> MapSet.delete(work.id)

    if MapSet.size(remaining) == 0 do
      Session.erase(state, {:unconfirmed, work.ref})
      %{state | unconfirmed_effects: Map.delete(state.unconfirmed_effects, work.ref)}
    else
      Session.record(state, {{:unconfirmed, work.ref}, remaining})
      put_in(state.unconfirmed_effects[work.ref], remaining)
    end
  end

  @spec retire_settled_checkpoint(map(), String.t()) :: map()
  def retire_settled_checkpoint(state, ref) do
    if Map.has_key?(state.retired_checkpoints, ref) and
         not match?(%{status: :running}, state.entries[ref]) and
         not Enum.any?(state.effect_workers, fn {_, work} -> work.ref == ref end) do
      {checkpoint, checkpoints} = Map.pop(state.retired_checkpoints, ref)
      {unconfirmed, remaining} = Map.pop(state.unconfirmed_effects, ref)
      retire_checkpoint(checkpoint, unconfirmed)
      Session.erase(state, {:checkpoint, ref})
      Session.erase(state, {:unconfirmed, ref})

      %{state | retired_checkpoints: checkpoints, unconfirmed_effects: remaining}
    else
      state
    end
  end

  defp retire_checkpoint(checkpoint, nil) when not is_nil(checkpoint),
    do: Task.Supervisor.start_child(TaskSupervisor, fn -> Checkpoint.retire(checkpoint) end)

  defp retire_checkpoint(_checkpoint, _unconfirmed), do: :ok
end
