defmodule Spectre.Server.Activities.Session do
  @moduledoc false

  # The Activities owner is the only process that writes the private recovery table.

  @spec execution_rows(map(), String.t(), map()) :: [tuple()]
  def execution_rows(state, ref, entry) do
    rows = [{{:entry, ref}, entry}]

    rows =
      if state.held_mounts[entry.key] == ref, do: [{{:held, entry.key}, ref} | rows], else: rows

    case entry.retry_of && state.entries[entry.retry_of] do
      %{restarted_as: ^ref} = previous -> [{{:entry, entry.retry_of}, previous} | rows]
      _ -> rows
    end
  end

  @spec record(map(), tuple() | [tuple()]) :: :ok | true
  def record(%{recovery: nil}, _row), do: :ok
  def record(state, row), do: :ets.insert(state.recovery, row)

  @spec erase(map(), term()) :: :ok | true
  def erase(%{recovery: nil}, _key), do: :ok
  def erase(state, key), do: :ets.delete(state.recovery, key)

  # The managed session inherits the private table if this process dies. Only
  # adopted executions and unacknowledged outcomes can be replayed safely.
  @spec load(map()) :: {map(), [{String.t(), map()}]}
  def load(state) do
    events = saved(state, :event) |> Map.values() |> Enum.sort() |> Enum.map(&elem(&1, 1))

    workers =
      Map.new(saved(state, :worker), fn {pid, work} ->
        {pid, %{work | monitor: Process.monitor(pid)}}
      end)

    checkpoints = saved(state, :checkpoint)
    entries = saved(state, :entry)

    state = %{
      state
      | held_mounts: saved(state, :held),
        input_waits: saved(state, :waits),
        input_focus: :ets.lookup_element(state.recovery, :input_focus, 2, nil),
        events: :queue.from_list(events),
        effect_workers: workers,
        retired_checkpoints: checkpoints,
        presentations: saved(state, :presentation),
        retired_presentations: saved(state, :retired_presentations),
        unconfirmed_effects: saved(state, :unconfirmed)
    }

    {state, Enum.sort_by(entries, fn {_, entry} -> entry[:terminated_at] end)}
  end

  defp saved(state, kind) do
    state.recovery
    |> :ets.match({{kind, :"$1"}, :"$2"})
    |> Map.new(fn [key, value] -> {key, value} end)
  end
end
