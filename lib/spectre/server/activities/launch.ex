defmodule Spectre.Server.Activities.Launch do
  @moduledoc false

  alias Spectre.Server.{Activities, ActivityMounts, GAM.Managed, TaskSupervisor}
  alias Spectre.Server.Activities.{Entries, Events, Transitions}

  # Callers resuming the same reservation share a single pending launch.
  @spec resume(map(), String.t(), GenServer.from()) :: {:reply, term(), map()} | {:noreply, map()}
  def resume(state, ref, from) do
    case Map.fetch(state.entries, ref) do
      {:ok, %{status: :reserved} = entry} ->
        launch(state, ref, %{entry | waiters: [from]})

      {:ok, %{status: :starting} = entry} ->
        {:noreply, Entries.put(state, ref, %{entry | waiters: [from | entry.waiters]})}

      {:ok, entry} ->
        {:reply, entry.result, state}

      :error ->
        {:reply, {:error, :unknown_activity}, state}
    end
  end

  defp launch(state, ref, entry) do
    case Entries.reactivate(state, ref, entry) do
      {:ok, state} -> launch_reserved(state, ref, entry)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp launch_reserved(state, ref, entry) do
    case ensure_supervisor(state) do
      {:ok, state} ->
        supervisor = state.supervisor
        owner = self()
        attempt = {make_ref(), supervisor, state.registry}
        token = {state.control, ref, attempt}
        name = {:via, Registry, {state.registry_name, {Activities, owner, ref}}}
        {module, opts} = entry.child

        # Starting a child can wait for its init. Keep the owner free to handle exits.
        child = {module, child_options(opts, owner, ref, entry.key, name, elem(attempt, 0))}

        registration = if state.managed, do: {state.managed, state.activity_control, ref}

        task =
          Task.Supervisor.async_nolink(TaskSupervisor, fn ->
            launch_child(child, {supervisor, owner, token}, registration)
          end)

        state = Entries.put(state, ref, %{entry | status: :starting, attempt: attempt})
        {:noreply, %{state | launches: Map.put(state.launches, task.ref, ref)}}

      {:error, reason} ->
        {:reply, {:error, reason}, Entries.remember_retryable(state, ref, entry)}
    end
  end

  defp launch_child(child, {supervisor, owner, token}, registration) do
    with :ok <- register(registration) do
      spec = Supervisor.child_spec(child, restart: :temporary)
      wrapped = %{spec | start: {Activities, :start_waiting, [spec.start, owner, token]}}
      DynamicSupervisor.start_child(supervisor, wrapped)
    end
  end

  defp register(nil), do: :ok
  defp register({managed, control, ref}), do: Managed.register_activity(managed, control, ref)

  defp child_options(opts, owner, ref, key, name, output_token) do
    opts = Keyword.put(opts, :name, name)

    case opts[:activity] do
      nil ->
        opts

      binding ->
        binding =
          Map.merge(binding, %{
            owner: owner,
            ref: ref,
            key: key,
            revision: 0,
            output_token: output_token
          })

        opts = Keyword.put(opts, :activity, binding)
        Keyword.update(opts, :checkpoint, nil, &ActivityMounts.checkpoint(&1, {:activity, ref}))
    end
  end

  defp ensure_supervisor(%{supervisor: nil} = state) do
    case Process.whereis(state.registry_name) do
      nil ->
        {:error, :server_registry_unavailable}

      registry ->
        with {:ok, supervisor} <- DynamicSupervisor.start_link(strategy: :one_for_one) do
          {:ok,
           %{
             state
             | supervisor: supervisor,
               registry: registry,
               registry_monitor: Process.monitor(registry)
           }}
        end
    end
  end

  defp ensure_supervisor(state) do
    if branch_available?(state, state.supervisor, state.registry),
      do: {:ok, state},
      else: {:error, :activity_supervisor_unavailable}
  end

  defp branch_available?(state, supervisor, registry) do
    state.supervisor == supervisor and state.registry == registry and is_pid(registry) and
      Process.alive?(supervisor) and Process.whereis(state.registry_name) == registry
  end

  @spec finish(map(), String.t(), term()) :: map()
  def finish(state, ref, result) do
    %{attempt: {_, supervisor, registry}} = entry = state.entries[ref]

    if branch_available?(state, supervisor, registry) do
      adopt(state, ref, result)
    else
      # Loss of infrastructure before adoption leaves the reservation retryable.
      Transitions.stop_waiting(entry.waiting)
      Enum.each(entry.waiters, &GenServer.reply(&1, {:error, :activity_supervisor_unavailable}))
      Entries.remember_retryable(state, ref, entry)
    end
  end

  @spec adopt(map(), String.t(), DynamicSupervisor.on_start_child()) :: map()
  def adopt(state, ref, {:ok, pid}) do
    monitor = Process.monitor(pid)
    entry = state.entries[ref]
    checkpoint = child_checkpoint(entry.child, ref)
    entry = Map.put(entry, :checkpoint, checkpoint)
    result = {:ok, ref}

    state =
      Entries.put(state, ref, %{
        entry
        | pid: pid,
          status: :running,
          result: result,
          child: nil,
          waiting: nil,
          waiters: []
      })

    # The child stays inert until the owner has adopted it.
    if state.activity_control,
      do: send(pid, {Activities, state.activity_control, :activate, ref}),
      else: send(pid, {:spectre_activity, :activate, ref})

    state = Events.emit(state, ref, state.entries[ref], :started)
    Enum.each(entry.waiters, &GenServer.reply(&1, result))
    %{state | children: Map.put(state.children, monitor, {ref, checkpoint})}
  end

  def adopt(state, ref, {:ok, pid, _info}), do: adopt(state, ref, {:ok, pid})
  def adopt(state, ref, {:error, reason}), do: Transitions.fail(state, ref, reason)
  def adopt(state, ref, :ignore), do: Transitions.fail(state, ref, :activity_start_ignored)

  defp child_checkpoint({Spectre.Server.Runtime, opts}, ref),
    do: ActivityMounts.checkpoint(opts[:checkpoint], {:activity, ref})

  defp child_checkpoint(_child, _ref), do: nil
end
