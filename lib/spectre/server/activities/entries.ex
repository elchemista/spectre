defmodule Spectre.Server.Activities.Entries do
  @moduledoc false

  alias Spectre.Server.{Activities, GAM.Managed, TaskSupervisor}
  alias Spectre.Server.Activities.Session

  # Reservations and failed launches are local until adoption. The command
  # and capacity indexes always follow the lifetime of the retained entry.

  @default_terminal_limit 256

  @spec terminal_limit(keyword()) :: {:ok, non_neg_integer() | :infinity} | :error
  def terminal_limit(opts) do
    limit = Keyword.get(opts, :terminal_limit, @default_terminal_limit)
    if limit == :infinity or (is_integer(limit) and limit >= 0), do: {:ok, limit}, else: :error
  end

  @spec reserve_mount(map(), term(), String.t(), keyword()) :: {:ok, map()} | :busy
  def reserve_mount(state, key, ref, registration) do
    if name_busy?(state, key) or not retry_available?(state, registration[:retry_of]) do
      :busy
    else
      opts = Keyword.merge(registration, as: key, type: {:mount, key})

      {:reply, {:ok, ^ref}, state} =
        reserve_available(state, registration[:command_id] || ref, nil, opts, ref)

      state = if registration[:restart], do: hold_mount(state, key, ref), else: state
      {:ok, state}
    end
  end

  @spec reserve(map(), term(), Activities.child(), keyword()) ::
          {:reply, {:ok, String.t()} | {:error, atom()}, map()}
  def reserve(state, command_id, child, opts) do
    case Map.fetch(state.commands, command_id) do
      {:ok, ref} ->
        if state.entries[ref].intent == intent(child, opts) and
             state.entries[ref].key == opts[:as] and
             state.entries[ref].parent == opts[:parent],
           do: {:reply, {:ok, ref}, state},
           else: {:reply, {:error, :activity_command_conflict}, state}

      :error ->
        reserve_new(state, command_id, child, opts)
    end
  end

  defp reserve_new(state, command_id, child, opts) do
    if retry_available?(state, opts[:retry_of]),
      do: reserve_execution(state, command_id, child, opts),
      else: {:reply, {:error, :activity_not_restartable}, state}
  end

  defp retry_available?(_state, nil), do: true

  defp retry_available?(state, ref),
    do: match?(%{status: :failed, restarted_as: nil, restart: {_, _, _}}, state.entries[ref])

  defp reserve_execution(state, command_id, child, opts) do
    key = opts[:as]

    cond do
      name_busy?(state, key) ->
        {:reply, {:error, :already_running}, state}

      at_activity_capacity?(state) ->
        {:reply, {:error, :activity_limit}, state}

      true ->
        reserve_available(state, command_id, child, opts)
    end
  end

  defp at_activity_capacity?(%{max_activities: :infinity}), do: false

  defp at_activity_capacity?(state),
    do:
      map_size(state.entries) - state.terminal_count - map_size(state.retryable) >=
        state.max_activities

  defp name_busy?(_state, nil), do: false

  defp name_busy?(state, key),
    do: Enum.any?(state.entries, &live_key?(state, &1, key))

  defp reserve_available(state, command_id, child, opts, ref \\ Spectre.Identity.uuid7()) do
    entry = %{
      command_id: command_id,
      child: child,
      intent: intent(child, opts),
      key: opts[:as],
      type: opts[:type],
      label: opts[:label],
      restart: opts[:restart],
      restarted_as: nil,
      retry_of: opts[:retry_of],
      parent: opts[:parent],
      status: :reserved,
      pid: nil,
      reason: nil,
      result: nil,
      attempt: nil,
      waiting: nil,
      waiters: [],
      revision: 0,
      transition: nil,
      last_control: nil
    }

    state =
      if previous = opts[:retry_of],
        do: put_in(state.entries[previous].restarted_as, ref),
        else: state

    state = put_in(state.commands[command_id], ref) |> update_live_children(entry.parent, 1)
    {:reply, {:ok, ref}, put(state, ref, entry)}
  end

  defp update_live_children(state, parent, delta) do
    case state.entries[parent] do
      %{status: :running} = entry ->
        put(state, parent, Map.update(entry, :live_children, delta, &(&1 + delta)))

      _ ->
        state
    end
  end

  defp intent(child, opts),
    do:
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary(Keyword.get(opts, :intent, child), [:deterministic])
      )

  defp live_key?(
         _state,
         {_ref, %{key: key, type: {:mount, key}, status: :running, pid: pid}},
         key
       ),
       do: is_pid(pid) and Process.alive?(pid)

  defp live_key?(state, {ref, entry}, key),
    do:
      entry.key == key and entry.status in [:reserved, :starting, :running] and
        not Map.has_key?(state.retryable, ref)

  @spec public(String.t(), map()) :: map()
  def public(ref, entry),
    do: %{
      ref: ref,
      key: entry.key,
      type: entry.type,
      label: entry.label,
      restartable: not is_nil(entry.restart) and is_nil(entry.restarted_as),
      retry_of: entry.retry_of,
      parent: entry.parent,
      status: entry.status,
      revision: entry.revision
    }

  @spec find(map(), term()) :: {:ok, map()} | {:error, :unknown_activity}
  def find(state, target) do
    case Map.fetch(state.entries, target) do
      {:ok, entry} ->
        {:ok, public(target, entry)}

      :error ->
        find_key(state, target)
    end
  end

  defp find_key(_state, nil), do: {:error, :unknown_activity}

  defp find_key(state, target) do
    case Enum.find(state.entries, &live_key?(state, &1, target)) do
      {ref, entry} -> {:ok, public(ref, entry)}
      nil -> {:error, :unknown_activity}
    end
  end

  @spec reactivate(map(), String.t(), map()) :: {:ok, map()} | {:error, atom()}
  def reactivate(state, ref, entry) do
    cond do
      not is_map_key(state.retryable, ref) ->
        {:ok, state}

      name_busy?(state, entry.key) ->
        {:error, :already_running}

      at_activity_capacity?(state) ->
        {:error, :activity_limit}

      true ->
        state = %{state | retryable: Map.delete(state.retryable, ref)}
        {:ok, update_live_children(state, entry.parent, 1)}
    end
  end

  # Failed launches never activate user callbacks. Their reservations can be
  # retried by command ID while retained, and release capacity and logical names.
  @spec remember_retryable(map(), String.t(), map()) :: map()
  def remember_retryable(state, ref, entry) do
    entry = %{entry | status: :reserved, attempt: nil, waiting: nil, waiters: []}
    state = state |> update_live_children(entry.parent, -1) |> put(ref, entry)
    retryable = Map.put(state.retryable, ref, System.unique_integer([:monotonic, :positive]))
    state = %{state | retryable: retryable}

    if map_size(retryable) > retryable_limit(state.max_activities) do
      {oldest, _} = Enum.min_by(retryable, &elem(&1, 1))
      forget_entry(state, oldest)
    else
      state
    end
  end

  defp retryable_limit(:infinity), do: @default_terminal_limit
  defp retryable_limit(limit), do: min(limit, @default_terminal_limit)

  @spec release_capacity(map(), String.t(), map()) :: map()
  def release_capacity(state, ref, entry) do
    if Map.has_key?(state.retryable, ref),
      do: %{state | retryable: Map.delete(state.retryable, ref)},
      else: update_live_children(state, entry.parent, -1)
  end

  @spec hold_mount(map(), term(), String.t()) :: map()
  def hold_mount(state, key, ref) do
    previous = state.held_mounts[key]
    state = %{state | held_mounts: Map.put(state.held_mounts, key, ref)}

    if previous && previous != ref && state.entries[previous],
      do: archive_terminal(state, previous),
      else: state
  end

  @spec remember_terminal(map(), String.t(), map()) :: map()
  def remember_terminal(state, ref, entry) do
    # The reliable terminal notice already persisted this entry in the same ETS write.
    state = %{
      state
      | terminal_count: state.terminal_count + 1,
        entries: Map.put(state.entries, ref, entry)
    }

    if state.held_mounts[entry.key] == ref, do: state, else: archive_terminal(state, ref)
  end

  defp archive_terminal(%{terminal_limit: :infinity} = state, _ref), do: state

  defp archive_terminal(state, ref) do
    terminal = :queue.in(ref, state.terminal)

    if state.archived_count == state.terminal_limit do
      {{:value, oldest}, terminal} = :queue.out(terminal)

      forget_entry(
        %{state | terminal: terminal, terminal_count: state.terminal_count - 1},
        oldest
      )
    else
      %{state | terminal: terminal, archived_count: state.archived_count + 1}
    end
  end

  defp forget_entry(state, ref) do
    {entry, entries} = Map.pop(state.entries, ref)
    Session.erase(state, {:entry, ref})
    Session.erase(state, {:retired_presentations, ref})
    retire_fence(state, ref)

    %{
      state
      | entries: entries,
        retryable: Map.delete(state.retryable, ref),
        retired_presentations: Map.delete(state.retired_presentations, ref),
        commands: Map.delete(state.commands, entry.command_id)
    }
  end

  defp retire_fence(%{managed: nil}, _ref), do: :ok

  defp retire_fence(%{managed: managed, activity_control: control}, ref),
    do:
      Task.Supervisor.start_child(TaskSupervisor, fn ->
        Managed.retire_activity(managed, control, ref)
      end)

  @spec put(map(), String.t(), map()) :: map()
  def put(state, ref, entry) do
    if entry.status in [:running, :cancelled, :failed, :completed] do
      rows = Session.execution_rows(state, ref, entry)
      Session.record(state, rows)
    end

    %{state | entries: Map.put(state.entries, ref, entry)}
  end
end
