defmodule Spectre.Server.TransportGuard do
  @moduledoc false

  alias Spectre.Server.Runtime

  def start(adapter, transport, context, generation) do
    caller = self()
    token = make_ref()
    project = if function_exported?(adapter, :cleanup_state, 1), do: adapter
    handle = cleanup_state(project, transport, transport)

    context =
      Map.take(context, [
        :consumer,
        :runtime,
        :interaction,
        :activity_output,
        :activity,
        :activity_mount,
        :session
      ])

    {:ok, pid} =
      Task.Supervisor.start_child(Spectre.Server.TaskSupervisor, fn ->
        monitor = Process.monitor(caller)
        owner = if is_pid(context[:runtime]), do: Process.monitor(context.runtime)
        watch(adapter, handle, context, generation, caller, monitor, owner, token)
      end)

    {pid, token, project, if(project, do: handle)}
  end

  # Preserve the latest full state for legacy adapters. Never retain their
  # growing state in the worker's guard tuple or compare it on every credit.
  def update({pid, token, nil, _} = guard, transport) do
    send(pid, {token, :transport, transport})
    guard
  end

  def update({pid, token, project, previous}, transport) do
    handle = cleanup_state(project, transport, previous)
    if handle !== previous, do: send(pid, {token, :transport, handle})
    {pid, token, project, handle}
  end

  def finish({pid, token, _, _}, result),
    do: send(pid, {token, :finish, terminal_status(result)})

  # A broken projection must not replace a usable handle with parser state.
  # At open the original adapter state is the only possible fallback.
  defp cleanup_state(nil, transport, _fallback), do: transport

  defp cleanup_state(adapter, transport, fallback) do
    adapter.cleanup_state(transport)
  rescue
    _ -> fallback
  catch
    _, _ -> fallback
  end

  defp watch(adapter, transport, context, generation, caller, monitor, owner, token) do
    receive do
      {^token, :transport, latest} ->
        watch(adapter, latest, context, generation, caller, monitor, owner, token)

      {^token, :finish, status} ->
        Process.demonitor(monitor, [:flush])
        if owner, do: Process.demonitor(owner, [:flush])
        finish_transport(adapter, transport, context, generation, status)

      {:DOWN, ^owner, :process, _runtime, _reason} ->
        Process.demonitor(monitor, [:flush])
        Process.exit(caller, :kill)
        finish_transport(adapter, transport, context, generation, {:error, :stream_interrupted})

      {:DOWN, ^monitor, :process, ^caller, _reason} ->
        if owner, do: Process.demonitor(owner, [:flush])
        finish_transport(adapter, transport, context, generation, {:error, :stream_interrupted})
    end
  end

  defp finish_transport(adapter, transport, context, generation, status) do
    if is_pid(context[:consumer]) do
      Runtime.notify_service(
        context,
        {:preview_end, context.interaction, generation, status}
      )
    end

    cond do
      status != :completed -> cleanup(adapter, :cancel, transport, :stream_interrupted)
      function_exported?(adapter, :close, 2) -> cleanup(adapter, :close, transport, :completed)
      true -> :ok
    end
  end

  defp terminal_status({:ok, _}), do: :completed
  defp terminal_status({:error, reason}), do: {:error, reason}
  defp terminal_status(_), do: {:error, :stream_interrupted}

  defp cleanup(adapter, callback, transport, reason) do
    task =
      Task.Supervisor.async_nolink(Spectre.Server.TaskSupervisor, fn ->
        safe_cleanup(adapter, callback, transport, reason)
      end)

    Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp safe_cleanup(adapter, callback, transport, reason) do
    apply(adapter, callback, [transport, reason])
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
