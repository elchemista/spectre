defmodule Spectre.Server.Activities do
  @moduledoc false

  use GenServer

  alias Spectre.Server.Activities.{
    Effects,
    Entries,
    Events,
    Launch,
    Prompts,
    Session,
    Transitions
  }

  alias Spectre.Server.Registry, as: ServerRegistry

  @output_queue_limit 32
  @output_size_limit 128 * 1024

  @type child :: {module(), keyword()}
  @type ref :: String.t()
  @type entry :: %{
          status: :reserved | :starting | :running | :completed | :failed | :cancelled,
          pid: pid() | nil,
          reason: term()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {settings, opts} =
      Keyword.split(opts, [
        :registry,
        :terminal_limit,
        :max_activities,
        :managed,
        :activity_control,
        :recovery
      ])

    GenServer.start_link(__MODULE__, settings, opts)
  end

  @spec start(pid(), term(), child(), keyword()) :: {:ok, ref()} | {:error, term()}
  def start(owner, command_id, child, opts \\ []) do
    GenServer.call(owner, {:start, command_id, child, opts}, :infinity)
  catch
    :exit, _ -> {:error, :activity_start_outcome_unknown}
  end

  @doc false
  def attach_mount(owner, token, key, activity, pid, registration),
    do:
      GenServer.call(
        owner,
        {:attach_mount, token, key, activity.ref, activity.output_token, pid, registration}
      )

  @doc false
  def mount_held?(owner, key), do: GenServer.call(owner, {:mount_held?, key})

  @doc false
  def restart_spec(owner, token, ref, parent),
    do: GenServer.call(owner, {:restart_spec, token, ref, parent})

  @spec reserve(pid(), term(), child(), keyword()) :: {:ok, ref()} | {:error, term()}
  def reserve(owner, command_id, child, opts \\ []),
    do: GenServer.call(owner, {:reserve, command_id, child, opts})

  @spec list(pid()) :: [map()]
  def list(owner), do: GenServer.call(owner, :list, 2_500)

  @spec view(pid(), term()) :: {:ok, map()} | {:error, atom()}
  def view(owner, target) do
    GenServer.call(owner, {:view, target}, 2_500)
  catch
    :exit, _ -> {:error, :activity_owner_unavailable}
  end

  @spec control(pid(), ref(), binary(), term(), keyword()) :: term()
  def control(owner, ref, id, operation, opts),
    do: GenServer.call(owner, {:control, ref, id, operation, opts}, :infinity)

  @spec submit(pid(), ref(), binary(), term(), keyword()) :: :ok
  def submit(owner, ref, id, operation, opts),
    do: GenServer.cast(owner, {:control, ref, id, operation, opts})

  @spec presentation(pid(), binary()) ::
          {:ok, pid(), reference(), non_neg_integer()} | {:error, atom()} | :error
  def presentation(owner, ref) do
    GenServer.call(owner, {:presentation, ref}, 2_500)
  catch
    :exit, _ -> {:error, :activity_owner_unavailable}
  end

  @doc false
  @spec input(pid(), nil | {binary(), {binary(), pos_integer()}}, Spectre.Input.t()) ::
          :ok | :unmatched | {:error, atom()}
  def input(owner, target, input) do
    GenServer.call(owner, {:input, target, input}, 2_500)
  catch
    :exit, {:noproc, _} -> {:error, :activity_owner_unavailable}
    :exit, _ -> {:error, :activity_input_outcome_unknown}
  end

  @spec report(pid(), ref(), term()) :: :ok
  def report(owner, ref, event), do: GenServer.cast(owner, {:report, ref, self(), event})

  @doc false
  @spec awaiting_children?(pid(), ref()) :: boolean()
  def awaiting_children?(owner, ref) do
    GenServer.call(owner, {:awaiting_children, ref})
  catch
    :exit, _ -> false
  end

  @doc false
  @spec output({pid(), ref(), reference(), non_neg_integer()}, term()) :: :ok
  def output({owner, ref, token, revision}, event) do
    if :erlang.external_size(event) <= @output_size_limit do
      # Each producer has at most one outstanding submission, even if a worker
      # emits many stream chunks while the consumer is suspended.
      GenServer.call(owner, {:output, ref, token, revision, event}, :infinity)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  @spec finish(pid(), ref(), non_neg_integer(), term()) :: :ok | :superseded | {:error, atom()}
  def finish(owner, ref, revision, event) do
    GenServer.call(owner, {:finish, ref, revision, event})
  catch
    :exit, _ -> {:error, :activity_owner_unavailable}
  end

  @doc false
  @spec acknowledge(pid(), reference(), binary()) :: :ok
  def acknowledge(owner, control, id), do: GenServer.cast(owner, {:ack, self(), control, id})

  @doc false
  @spec replace_storage(pid(), reference()) :: :ok | {:error, :untrusted_activity_transport}
  def replace_storage(owner, control), do: GenServer.call(owner, {:replace_storage, control})

  @doc false
  @spec resume_delivery(pid(), reference(), reference()) :: :ok
  def resume_delivery(owner, control, generation),
    do: GenServer.cast(owner, {:resume_delivery, self(), control, generation})

  @doc false
  @spec track_effect({pid(), reference()}, ref(), binary(), pid()) :: :ok | {:error, atom()}
  def track_effect({owner, control}, ref, id, worker) do
    GenServer.call(owner, {:track_effect, control, ref, id, worker})
  catch
    :exit, _ -> {:error, :activity_owner_unavailable}
  end

  @doc false
  @spec settle_effect({pid(), reference()}, term()) :: :ok
  def settle_effect({owner, control}, result),
    do: GenServer.cast(owner, {:settle_effect, control, self(), Effects.classify(result)})

  @spec resume(pid(), ref()) :: {:ok, ref()} | {:error, term()}
  def resume(owner, ref), do: GenServer.call(owner, {:resume, ref}, :infinity)

  @doc false
  @spec recover_start(pid(), binary(), term()) :: {:ok, map()} | {:error, term()}
  def recover_start(owner, command_id, key) do
    with {:ok, ref} <- GenServer.call(owner, {:recover_start, command_id}, :infinity) do
      {:ok, %{ref: ref, key: key}}
    end
  catch
    :exit, _ -> {:error, :activity_start_outcome_unknown}
  end

  @spec lookup(pid(), ref()) :: {:ok, entry()} | {:error, :unknown_activity}
  def lookup(owner, ref), do: GenServer.call(owner, {:lookup, ref})

  @spec supervisor(pid()) :: pid() | nil
  def supervisor(owner), do: GenServer.call(owner, :supervisor)

  @doc false
  @spec start_waiting({module(), atom(), [term()]}, pid(), tuple()) ::
          DynamicSupervisor.on_start_child()
  def start_waiting({module, function, args}, owner, token) do
    # The supervisor executes this MFA even if the Task awaiting its reply dies.
    case apply(module, function, args) do
      {:ok, pid} = result when is_pid(pid) ->
        send(owner, {__MODULE__, token, pid})
        result

      {:ok, pid, _info} = result when is_pid(pid) ->
        send(owner, {__MODULE__, token, pid})
        result

      {:error, _reason} = error ->
        error

      :ignore ->
        :ignore

      _ ->
        {:error, :invalid_activity_child_start}
    end
  end

  @impl true
  def init(opts) do
    case Entries.terminal_limit(opts) do
      :error ->
        {:stop, :invalid_terminal_limit}

      {:ok, limit} ->
        Process.flag(:trap_exit, true)

        {:ok,
         %{
           supervisor: nil,
           registry_name: Keyword.get(opts, :registry, ServerRegistry),
           registry: nil,
           registry_monitor: nil,
           control: make_ref(),
           commands: %{},
           entries: %{},
           recovery: opts[:recovery],
           held_mounts: %{},
           retryable: %{},
           launches: %{},
           children: %{},
           terminal: :queue.new(),
           terminal_count: 0,
           archived_count: 0,
           terminal_limit: limit,
           max_activities: Keyword.get(opts, :max_activities, :infinity),
           managed: opts[:managed],
           activity_control: opts[:activity_control],
           root: nil,
           root_control: nil,
           delivery_paused: false,
           events: :queue.new(),
           delivery: nil,
           effect_workers: %{},
           retired_checkpoints: %{},
           unconfirmed_effects: %{},
           transitions: %{},
           input_waits: %{},
           input_focus: nil,
           presentations: %{},
           retired_presentations: %{}
         }}
    end
  end

  @impl true
  def handle_call(
        {:attach_mount, token, key, ref, output, pid, registration},
        _,
        %{activity_control: token} = state
      )
      when is_reference(token) do
    case Entries.reserve_mount(state, key, ref, registration) do
      {:ok, state} ->
        state = put_in(state.entries[ref].attempt, {output, nil, nil})
        {:reply, :ok, Launch.adopt(state, ref, {:ok, pid})}

      :busy ->
        {:reply, {:error, :already_running}, state}
    end
  end

  def handle_call({:attach_mount, _, _, _, _, _, _}, _, state),
    do: {:reply, {:error, :untrusted_activity_transport}, state}

  def handle_call({:mount_held?, key}, _, state),
    do: {:reply, Map.has_key?(state.held_mounts, key), state}

  def handle_call({:restart_spec, token, ref, parent}, _, %{activity_control: token} = state)
      when is_reference(token) do
    case state.entries[ref] do
      %{parent: ^parent, status: :failed, restarted_as: nil, restart: {_, _, _} = spec} ->
        {:reply, {:ok, spec}, state}

      %{parent: ^parent} ->
        {:reply, {:error, :activity_not_restartable}, state}

      _ ->
        {:reply, {:error, :unknown_activity}, state}
    end
  end

  def handle_call({:restart_spec, _, _, _}, _, state),
    do: {:reply, {:error, :unknown_activity}, state}

  def handle_call({:start, command_id, child, opts}, from, state) do
    case handle_call({:reserve, command_id, child, opts}, from, state) do
      {:reply, {:ok, ref}, state} -> Launch.resume(state, ref, from)
      {:reply, {:error, _}, _state} = error -> error
    end
  end

  def handle_call({:reserve, command_id, child, opts}, _from, %{managed: managed} = state)
      when is_pid(managed) do
    if opts[:generation] == state.activity_control,
      do: Entries.reserve(state, command_id, child, opts),
      else: {:reply, {:error, :gam_storage_recovered}, state}
  end

  def handle_call({:reserve, command_id, child, opts}, _from, state) do
    Entries.reserve(state, command_id, child, opts)
  end

  def handle_call(:list, _from, state),
    do:
      {:reply, Enum.map(state.entries, fn {ref, entry} -> Entries.public(ref, entry) end), state}

  def handle_call({:output, ref, token, revision, event}, _from, state) do
    case state.entries[ref] do
      %{status: :running, revision: ^revision, attempt: {^token, _, _}} = entry ->
        if :queue.len(state.events) < @output_queue_limit,
          do: {:reply, :ok, Events.emit(state, ref, entry, {:output, event})},
          else: {:reply, :ok, state}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:view, target}, _from, state),
    do: {:reply, Entries.find(state, target), state}

  def handle_call({:presentation, ref}, _from, state),
    do: {:reply, Prompts.presentation(state, ref), state}

  def handle_call({:input, target, input}, {root, _}, %{root: root} = state),
    do: Prompts.input(state, target, input)

  def handle_call({:input, _, _}, _from, state),
    do: {:reply, {:error, :untrusted_activity_transport}, state}

  def handle_call({:control, ref, id, command, opts}, from, state),
    do: Transitions.command(state, ref, id, command, opts, from)

  def handle_call({:resume, ref}, from, state),
    do: Launch.resume(state, ref, from)

  def handle_call({:recover_start, command_id}, from, state) do
    case Map.fetch(state.commands, command_id) do
      {:ok, ref} -> Launch.resume(state, ref, from)
      :error -> {:reply, {:error, :activity_start_outcome_unknown}, state}
    end
  end

  def handle_call({:lookup, ref}, _from, state) do
    result =
      case Map.fetch(state.entries, ref) do
        {:ok, entry} -> {:ok, Map.take(entry, [:status, :pid, :reason])}
        :error -> {:error, :unknown_activity}
      end

    {:reply, result, state}
  end

  def handle_call(:supervisor, _from, state), do: {:reply, state.supervisor, state}

  def handle_call({:finish, ref, revision, {status, _} = event}, {caller, _}, state)
      when status in [:completed, :failed] do
    case state.entries[ref] do
      %{pid: ^caller, status: :running, revision: ^revision} = entry ->
        {:reply, :ok, report_entry(state, ref, entry, event)}

      %{pid: ^caller, status: :running} = entry ->
        {:reply, :superseded, Events.emit(state, ref, entry, {:superseded, revision, event})}

      _ ->
        {:reply, {:error, :inactive_activity}, state}
    end
  end

  def handle_call({:replace_storage, control}, {managed, _}, %{managed: managed} = state)
      when is_reference(control) do
    {:reply, :ok, close_storage_generation(state, control)}
  end

  def handle_call({:replace_storage, _}, _from, state),
    do: {:reply, {:error, :untrusted_activity_transport}, state}

  def handle_call({:awaiting_children, ref}, {caller, _}, state) do
    active? =
      case state.entries[ref] do
        %{pid: ^caller, status: :running} = entry ->
          Map.has_key?(entry, :child_delivery) or Map.get(entry, :live_children, 0) > 0

        _ ->
          false
      end

    {:reply, active?, state}
  end

  def handle_call(
        {:track_effect, control, ref, id, worker},
        {managed, _},
        %{managed: managed, activity_control: control} = state
      )
      when is_reference(control) do
    {:reply, :ok, Effects.track(state, ref, id, worker, control)}
  end

  def handle_call({:track_effect, _, _, _, _}, _from, state),
    do: {:reply, {:error, :untrusted_activity_transport}, state}

  @impl true
  def handle_cast({:control, ref, id, action, opts}, state) do
    case Transitions.command(state, ref, id, action, opts, nil) do
      {:reply, result, state} ->
        {:noreply, Transitions.emit_result(state, ref, id, result)}

      {:noreply, _} = deferred ->
        deferred
    end
  end

  def handle_cast(
        {:ack, pid, control, id},
        %{root: pid, root_control: control, delivery: {id, _, _}} = state
      ),
      do: {:noreply, Events.acknowledge(state, id)}

  def handle_cast({:ack, _, _, _}, state), do: {:noreply, state}

  def handle_cast(
        {:resume_delivery, pid, control, generation},
        %{root: pid, root_control: control, delivery_paused: true, activity_control: generation} =
          state
      ),
      do: {:noreply, Events.resume(state)}

  def handle_cast({:resume_delivery, _, _, _}, state), do: {:noreply, state}

  def handle_cast({:settle_effect, control, worker, result}, state) do
    case state.effect_workers[worker] do
      %{control: ^control} = work -> {:noreply, Effects.settle(state, worker, work, result)}
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:report, ref, caller, event}, state) do
    case state.entries[ref] do
      %{pid: ^caller, status: :running} = entry ->
        {:noreply, report_entry(state, ref, entry, event)}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(
        {:"ETS-TRANSFER", table, managed, :activities},
        %{recovery: table, managed: managed} = state
      )
      when is_reference(table) and is_pid(managed) do
    {:noreply, restore_session(state)}
  end

  def handle_info(
        {__MODULE__, token, :bind_root, pid, control},
        %{activity_control: token} = state
      )
      when is_reference(token) do
    if state.root != pid or state.root_control != control do
      state = %{state | root: pid, root_control: control}

      events =
        if state.delivery, do: :queue.in_r(state.delivery, state.events), else: state.events

      {:noreply, Events.resume(%{state | events: events, delivery: nil})}
    else
      {:noreply, state}
    end
  end

  def handle_info({monitor, result}, state) when is_map_key(state.transitions, monitor) do
    Process.demonitor(monitor, [:flush])
    {:noreply, Transitions.finish(state, monitor, result)}
  end

  def handle_info({:DOWN, monitor, :process, _, reason}, state)
      when is_map_key(state.transitions, monitor),
      do: {:noreply, Transitions.finish(state, monitor, {:error, reason})}

  def handle_info({:retry_control, %{ref: ref, id: id} = request}, state) do
    case state.entries[ref] do
      %{transition: ^id} -> {:noreply, Transitions.fence_async(state, request)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({__MODULE__, {control, ref, attempt}, pid}, %{control: control} = state) do
    case Map.get(state.entries, ref) do
      %{status: :starting, attempt: ^attempt} = entry ->
        {:noreply, Entries.put(state, ref, %{entry | waiting: pid})}

      %{status: :running, attempt: ^attempt, pid: ^pid} ->
        {:noreply, state}

      _ ->
        Transitions.stop_waiting(pid)
        {:noreply, state}
    end
  end

  def handle_info({monitor, result}, state) when is_map_key(state.launches, monitor) do
    Process.demonitor(monitor, [:flush])
    {ref, launches} = Map.pop(state.launches, monitor)
    {:noreply, Launch.finish(%{state | launches: launches}, ref, result)}
  end

  def handle_info({:DOWN, monitor, :process, _, reason}, state)
      when is_map_key(state.launches, monitor) do
    {ref, launches} = Map.pop(state.launches, monitor)
    {:noreply, Launch.finish(%{state | launches: launches}, ref, {:error, reason})}
  end

  def handle_info({:DOWN, monitor, :process, _, reason}, state)
      when is_map_key(state.children, monitor) do
    {{ref, checkpoint}, children} = Map.pop(state.children, monitor)
    state = %{state | children: children} |> Transitions.child_down(ref, reason)
    if checkpoint, do: Session.record(state, {{:checkpoint, ref}, checkpoint})
    state = put_in(state.retired_checkpoints[ref], checkpoint)
    {:noreply, Effects.retire_settled_checkpoint(state, ref)}
  end

  def handle_info({:DOWN, monitor, :process, worker, _}, state)
      when is_map_key(state.effect_workers, worker) do
    case state.effect_workers[worker] do
      %{monitor: ^monitor} = work ->
        {:noreply, Effects.settle(state, worker, work, :unknown)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _, _}, %{registry_monitor: monitor} = state) do
    Process.exit(state.supervisor, :shutdown)
    {:noreply, %{state | registry: nil, registry_monitor: nil}}
  end

  def handle_info({:EXIT, supervisor, _}, %{supervisor: supervisor} = state) do
    if state.registry_monitor, do: Process.demonitor(state.registry_monitor, [:flush])
    {:noreply, %{state | supervisor: nil, registry: nil, registry_monitor: nil}}
  end

  def handle_info({:EXIT, managed, reason}, %{managed: managed} = state),
    do: {:stop, reason, state}

  def handle_info({:EXIT, _old_branch, _reason}, %{managed: managed} = state)
      when is_pid(managed),
      do: {:noreply, state}

  def handle_info({:EXIT, _parent, reason}, state), do: {:stop, reason, state}
  def handle_info(_, state), do: {:noreply, state}

  defp report_entry(
         state,
         ref,
         %{revision: rev, transition: nil} = entry,
         {:message, rev, id, payload}
       ) do
    event = {:message, payload}

    case entry.parent do
      nil -> Events.enqueue(state, id, Entries.public(ref, entry), event)
      _parent -> Events.to_parent(state, ref, entry, event)
    end
  end

  defp report_entry(state, ref, %{transition: nil} = entry, {status, _} = event)
       when status in [:completed, :failed] do
    {:noreply, state} = Transitions.start(state, ref, entry, Spectre.Identity.uuid7(), event, [])
    state
  end

  defp report_entry(state, ref, entry, {status, _} = event) when status in [:completed, :failed],
    do: Entries.put(state, ref, Map.put_new(entry, :terminal_report, event))

  defp report_entry(state, ref, entry, {:effect, {:governed_unknown, %{command_id: id}}} = event),
    do: Events.enqueue(state, Effects.unknown_id(id), Entries.public(ref, entry), event)

  defp report_entry(
         state,
         ref,
         %{revision: revision, transition: nil} = entry,
         {:idle, revision}
       ),
       do: Events.emit(state, ref, entry, :idle)

  defp report_entry(state, ref, %{child_delivery: id} = entry, {:child_ack, id}),
    do: Events.acknowledge_child(state, ref, entry)

  defp report_entry(state, ref, entry, event), do: Prompts.report(state, ref, entry, event)

  defp close_storage_generation(state, control) do
    state = %{state | delivery_paused: true}

    if state.supervisor do
      Process.unlink(state.supervisor)
      Process.exit(state.supervisor, :shutdown)
    end

    if state.registry_monitor, do: Process.demonitor(state.registry_monitor, [:flush])

    Enum.each(state.transitions, fn {monitor, request} ->
      Process.demonitor(monitor, [:flush])
      Enum.each(request.from, &GenServer.reply(&1, {:error, :gam_storage_recovered}))
    end)

    Enum.each(state.launches, fn {monitor, _ref} -> Process.demonitor(monitor, [:flush]) end)

    state =
      Enum.reduce(state.entries, state, fn
        {ref, %{type: {:mount, _}, status: :running, pid: pid}}, acc when is_pid(pid) ->
          send(pid, {__MODULE__, state.activity_control, :storage_generation, ref, control})
          acc

        {ref, %{status: status}}, acc when status in [:starting, :reserved, :running] ->
          Transitions.fail(acc, ref, :gam_storage_recovered)

        _, acc ->
          acc
      end)

    %{
      state
      | supervisor: nil,
        registry: nil,
        registry_monitor: nil,
        activity_control: control,
        transitions: %{},
        launches: %{}
    }
  end

  defp restore_session(state) do
    {state, entries} = Session.load(state)
    checkpoints = state.retired_checkpoints

    state =
      Enum.reduce(entries, state, fn {ref, entry}, acc ->
        acc = put_in(acc.commands[entry.command_id], ref)
        restore_execution(acc, ref, entry)
      end)

    Enum.reduce(Map.keys(checkpoints), state, &Effects.retire_settled_checkpoint(&2, &1))
  end

  defp restore_execution(state, ref, %{status: :running} = entry) do
    state = Entries.put(state, ref, entry)

    state =
      if is_pid(entry.pid) do
        monitor = Process.monitor(entry.pid)

        if match?({:mount, _}, entry.type) do
          send(entry.pid, {__MODULE__, state.activity_control, :rebind, ref, self()})
          send(entry.pid, {__MODULE__, state.activity_control, :activate, ref})
        end

        %{state | children: Map.put(state.children, monitor, {ref, entry[:checkpoint]})}
      else
        state
      end

    cond do
      request = entry[:control_request] ->
        Transitions.fence_async(state, request)

      is_nil(entry.pid) ->
        Transitions.child_down(state, ref, Map.get(entry, :exit_reason, :activity_crashed))

      true ->
        state
    end
  end

  defp restore_execution(state, ref, entry), do: Entries.remember_terminal(state, ref, entry)
end
