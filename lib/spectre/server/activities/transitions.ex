defmodule Spectre.Server.Activities.Transitions do
  @moduledoc false

  alias Spectre.Server.{Activities, GAM.Managed, TaskSupervisor}
  alias Spectre.Server.Activities.{Effects, Entries, Events, Prompts, Session}

  @initial_fence_retry 1_000
  @max_fence_retry 30_000

  # Serialize control with child completion. A revision, cancellation or
  # terminal report waits for the managed fence before becoming visible.
  @spec command(map(), String.t(), String.t(), term(), keyword(), GenServer.from() | nil) ::
          {:reply, term(), map()} | {:noreply, map()}
  def command(state, ref, id, command, opts, from) do
    case Map.get(state.entries, ref) do
      %{last_control: {^id, result}} -> {:reply, result, state}
      %{status: :running} = entry -> control_entry(state, ref, entry, id, command, opts, from)
      nil -> {:reply, {:error, :unknown_activity}, state}
      _ -> {:reply, {:error, :inactive_activity}, state}
    end
  end

  defp control_entry(state, ref, entry, id, command, opts, from) do
    expected = Keyword.get(opts, :if_revision, entry.revision)

    cond do
      entry.transition == id ->
        {:reply, {:pending, id}, state}

      entry.transition ->
        {:reply, {:error, :activity_busy}, state}

      expected != entry.revision ->
        {:reply, {:error, :superseded}, state}

      fenced?(command) ->
        start(state, ref, entry, id, command, List.wrap(from))

      true ->
        send(
          entry.pid,
          {Activities, state.activity_control, :signal, entry.revision, elem(command, 1)}
        )

        result = {:ok, Entries.public(ref, entry)}
        state = Entries.put(state, ref, %{entry | last_control: {id, result}})
        state = if from, do: emit_result(state, ref, id, result), else: state
        {:reply, result, state}
    end
  end

  defp fenced?({:signal, {:revise, _}}), do: true
  defp fenced?(command), do: command == :cancel or match?({:failed, _}, command)

  @spec start(map(), String.t(), map(), String.t(), term(), [GenServer.from()]) ::
          {:noreply, map()}
  def start(state, ref, entry, id, command, from) do
    request = %{
      ref: ref,
      id: id,
      revision: entry.revision,
      command: command,
      from: from,
      retry_in: @initial_fence_retry
    }

    entry = Map.merge(entry, %{transition: id, control_request: %{request | from: []}})
    state = Entries.put(state, ref, entry)

    if is_pid(entry.pid),
      do: send(entry.pid, {Activities, state.activity_control, :pause, entry.revision})

    {:noreply, fence_async(state, request)}
  end

  @spec fence_async(map(), map()) :: map()
  def fence_async(state, request) do
    %{managed: managed, activity_control: control} = state

    task =
      Task.Supervisor.async_nolink(TaskSupervisor, fn ->
        kind = if match?({:signal, _}, request.command), do: :revise, else: :cancel

        Managed.fence_activity(managed, control, %{
          ref: request.ref,
          revision: request.revision,
          transition_id: request.id,
          kind: kind
        })
      end)

    %{state | transitions: Map.put(state.transitions, task.ref, request)}
  end

  @spec finish(map(), reference(), tuple()) :: map()
  def finish(state, monitor, result) do
    {%{ref: ref, id: id} = request, transitions} = Map.pop(state.transitions, monitor)
    state = %{state | transitions: transitions}

    if retry_fence?(result) do
      Enum.each(request.from, &GenServer.reply(&1, {:pending, id}))
      retry = %{request | from: [], retry_in: min(request.retry_in * 2, @max_fence_retry)}
      Process.send_after(self(), {:retry_control, retry}, request.retry_in)
      state
    else
      complete_control(state, ref, id, request, result)
    end
  end

  defp retry_fence?({:ok, _}), do: false

  defp retry_fence?({:error, reason}),
    do:
      reason not in [
        :superseded,
        :unknown_activity,
        :activity_transition_conflict,
        :invalid_activity_fence
      ]

  defp complete_control(state, ref, id, request, result) do
    {reply, state} = control_result(state, ref, request.command, result)
    Enum.each(request.from, &GenServer.reply(&1, reply))

    state =
      if match?({:signal, _}, request.command) or request.command == :cancel,
        do: emit_result(state, ref, id, reply),
        else: state

    case state.entries[ref] do
      nil ->
        state

      %{transition: ^id} = entry ->
        Entries.put(
          state,
          ref,
          entry
          |> Map.delete(:control_request)
          |> Map.merge(%{transition: nil, last_control: {id, reply}})
        )

      _ ->
        state
    end
  end

  @spec emit_result(map(), String.t(), String.t(), term()) :: map()
  def emit_result(state, ref, id, result) do
    if entry = state.entries[ref],
      do: Events.emit(state, ref, entry, {:signalled, id, result}),
      else: state
  end

  defp control_result(state, ref, {:signal, signal}, {:ok, revision}) do
    entry = %{state.entries[ref] | revision: revision}

    if is_pid(entry.pid) and not Map.has_key?(entry, :terminal_report) do
      send(entry.pid, {Activities, state.activity_control, :signal, revision, signal})
      state = state |> Prompts.clear(ref) |> Entries.put(ref, entry)
      {{:ok, Entries.public(ref, entry)}, state}
    else
      {:noreply, state} =
        start(
          state,
          ref,
          entry,
          Spectre.Identity.uuid7(),
          child_terminal_report(entry, Map.get(entry, :exit_reason, :normal)),
          []
        )

      {{:error, :inactive_activity}, state}
    end
  end

  defp control_result(state, ref, :cancel, {:ok, revision}) do
    entry = %{state.entries[ref] | revision: revision}

    if is_pid(entry.pid),
      do: send(entry.pid, {Activities, state.activity_control, :cancel, revision})

    state =
      case entry.type do
        {:mount, key} -> Entries.hold_mount(state, key, ref)
        _ -> state
      end

    state = terminal(state, ref, entry, :cancelled, :cancelled)
    {{:ok, %{ref: ref, key: entry.key, status: :cancelled, revision: revision}}, state}
  end

  defp control_result(state, ref, {status, _} = event, {:ok, revision})
       when status in [:completed, :failed] do
    entry = %{state.entries[ref] | revision: revision}
    {:ok, terminal(state, ref, entry, status, event)}
  end

  defp control_result(state, ref, _command, error) do
    entry = state.entries[ref]

    if is_pid(entry.pid),
      do: send(entry.pid, {Activities, state.activity_control, :cancel, entry.revision + 1})

    {error, terminal(state, ref, entry, :failed, {:failed, error})}
  end

  @spec child_down(map(), String.t(), term()) :: map()
  def child_down(state, ref, reason) do
    reason = child_exit(reason)

    case state.entries[ref] do
      %{status: :running, transition: transition} = entry when not is_nil(transition) ->
        Entries.put(state, ref, Map.merge(entry, %{pid: nil, exit_reason: reason}))

      %{status: :running} = entry when is_pid(state.managed) ->
        {:noreply, state} =
          start(
            state,
            ref,
            %{entry | pid: nil},
            Spectre.Identity.uuid7(),
            child_terminal_report(entry, reason),
            []
          )

        state

      %{status: :running} = entry when reason == :normal ->
        terminal(state, ref, entry, :completed, {:completed, nil})

      %{status: :running} ->
        fail(state, ref, reason)

      _ ->
        state
    end
  end

  defp child_exit(reason) when reason in [:normal, :shutdown, :killed], do: reason
  defp child_exit(_reason), do: :activity_crashed

  defp child_terminal_report(%{terminal_report: report}, _reason), do: report
  defp child_terminal_report(_entry, :normal), do: {:completed, nil}
  defp child_terminal_report(_entry, reason), do: {:failed, reason}

  @spec fail(map(), String.t(), term()) :: map()
  def fail(state, ref, reason) do
    entry = state.entries[ref]
    stop_waiting(entry.waiting)
    result = entry.result || {:error, reason}
    Enum.each(entry.waiters, &GenServer.reply(&1, result))

    terminal(
      state,
      ref,
      %{
        entry
        | status: :failed,
          pid: nil,
          reason: reason,
          result: result,
          attempt: nil,
          waiting: nil,
          waiters: []
      },
      :failed,
      {:failed, reason}
    )
  end

  @spec stop_waiting(pid() | nil) :: :ok | true
  def stop_waiting(nil), do: :ok
  def stop_waiting(pid), do: Process.exit(pid, :kill)

  defp terminal(state, ref, entry, status, event) do
    entry =
      %{entry | status: status, pid: nil, restart: if(status == :failed, do: entry.restart)}
      |> Map.drop([
        :child_delivery,
        :child_events,
        :live_children,
        :control_request,
        :child,
        :attempt,
        :waiting,
        :waiters,
        :terminal_report,
        :exit_reason,
        :checkpoint
      ])
      |> Map.put(:terminated_at, System.unique_integer([:monotonic]))

    state = Entries.release_capacity(state, ref, entry)
    # Write the final state and its notice together before sending anything to the Root.
    state =
      if state.root || state.managed do
        Events.enqueue(
          state,
          Spectre.Identity.uuid7(),
          Entries.public(ref, entry),
          event,
          Session.execution_rows(state, ref, entry)
        )
      else
        state
      end

    state
    |> Events.to_parent(ref, entry, event)
    |> Prompts.clear(ref)
    |> Entries.remember_terminal(ref, entry)
    |> Effects.retire_settled_checkpoint(ref)
  end
end
