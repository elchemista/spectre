defmodule Spectre.Server.GAM.Managed.ActivityOwner do
  @moduledoc false

  alias Spectre.Server.Activities

  @spec authorized?(map(), term()) :: boolean()
  def authorized?(%{activity_owner: {owner, control}}, control),
    do: Process.alive?(owner)

  def authorized?(_state, _control), do: false

  # The managed owner is the ETS heir. Bind the current Root whenever
  # returning a coordinator, including after a worker or runtime restart.
  @spec obtain(map(), :existing | :start) ::
          {:reply, {:ok, {pid(), reference()} | nil} | {:error, term()}, map()}
  def obtain(%{activity_owner: {pid, control}} = state, mode) do
    if Process.alive?(pid) do
      send(
        pid,
        {Activities, control, :bind_root, state.options[:runtime],
         state.options[:runtime_control]}
      )

      {:reply, {:ok, {pid, control}}, state}
    else
      obtain(replace_lost(state), mode)
    end
  end

  def obtain(state, :existing), do: {:reply, {:ok, nil}, state}

  def obtain(state, :start) do
    control = Map.get_lazy(state, :activity_control, &make_ref/0)
    limit = Keyword.get(state.options[:options] || [], :max_activities, :infinity)

    table =
      Map.get_lazy(state, :activity_table, fn ->
        :ets.new(:activities, [:private, :ordered_set, {:heir, self(), :activities}])
      end)

    state = Map.merge(state, %{activity_table: table, activity_control: control})

    case Activities.start_link(
           managed: self(),
           activity_control: control,
           max_activities: limit,
           recovery: table
         ) do
      {:ok, pid} ->
        :ets.give_away(table, pid, :activities)

        state = Map.put(state, :activity_owner, {pid, control})
        obtain(state, :existing)

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  @spec replace_lost(map()) :: map()
  def replace_lost(state) do
    {previous, _} = state.activity_owner

    send(
      state.options[:runtime],
      {Spectre.Server.Runtime, state.options[:runtime_control], :activity_coordinator_down,
       previous}
    )

    state = Map.delete(state, :activity_owner)

    if state.closing do
      state
    else
      {:reply, _result, state} = obtain(state, :start)
      state
    end
  end

  @spec replace_storage(map()) :: map()
  def replace_storage(%{activity_owner: {pid, _}} = state),
    do: replace_storage(state, pid, make_ref())

  def replace_storage(state), do: state

  defp replace_storage(state, pid, control) do
    replace_coordinator_generation(state, pid, control)
  catch
    :exit, _ ->
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^monitor, :process, ^pid, _} -> :ok
      end

      state = replace_lost(state)
      {replacement, _} = state.activity_owner
      replace_coordinator_generation(state, replacement, control)
  end

  defp replace_coordinator_generation(state, pid, control) do
    :ok = Activities.replace_storage(pid, control)
    %{state | activity_owner: {pid, control}, activity_control: control}
  end
end
