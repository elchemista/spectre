defmodule Spectre.Server.Runtime.Transitions do
  @moduledoc false

  # Interprets worker outcomes after acquisition or replay. Pending results must
  # still belong to a live wait before they can advance the conversation.
  alias Spectre.Server.{ActivityMounts, Command, Inbox, PendingLifecycle}
  alias Spectre.Server.GAM.Managed

  alias Spectre.Server.Runtime.{
    Callbacks,
    Commands,
    Consent,
    Entry,
    Input,
    Lifecycle,
    Navigation,
    Notifications,
    Turn,
    Waits
  }

  def worker_result(state, %{pending_id: id} = worker, result) when not is_nil(id) do
    if Map.has_key?(state.pending, id),
      do: apply_result(state, worker, result),
      else: state
  end

  def worker_result(state, worker, result), do: apply_result(state, worker, result)

  def apply_result(state, %{kind: :interrupt, event: event}, :cont),
    do: Input.after_interrupt(state, event)

  def apply_result(state, %{kind: :interrupt, event: event}, {:interrupt, key, metadata}) do
    if not is_nil(state.foreground) and PendingLifecycle.configured?(state) do
      event = %{event | routing: Map.put(metadata, :route_key, key)}

      commands = [
        %Command{
          kind: :route_current_input,
          args: [],
          opts: [suspend: state.foreground, lifecycle_interrupt: true]
        },
        %Command{kind: :dispatch_interrupt, args: [], opts: []}
      ]

      Commands.enqueue(state, commands, event)
    else
      state = if state.foreground, do: Waits.suspend(state, state.foreground), else: state
      apply_result(state, %{kind: :route, event: event}, {:ok, key, metadata})
    end
  end

  def apply_result(state, %{kind: :pre_route, event: event}, {:activity_chat, decision}),
    do: Callbacks.conversation(state, :activity_chat, [decision], event)

  def apply_result(state, %{kind: :pre_route, event: event}, :cont) do
    event = Map.put(event, :pre_route_done, true)
    Input.route(Turn.update_current(state, event), event)
  end

  def apply_result(state, %{kind: :pre_route, event: event}, {:handled, text}) do
    Callbacks.conversation(
      state,
      :handle_result,
      [:pre_route, {:generated, %{text: text, proposals: []}}],
      event
    )
  end

  def apply_result(state, %{kind: :interrupt, event: event}, {:error, reason}) do
    Notifications.emit(state, {:routing_evidence_error, Turn.event_id(event), :interrupt, reason})
    Input.after_interrupt(state, event)
  end

  def apply_result(state, %{kind: :pre_route, event: event}, {:error, reason}),
    do: Callbacks.conversation(state, :handle_result, [:pre_route, {:error, reason}], event)

  def apply_result(state, %{kind: :summarize} = worker, result),
    do: Input.summarized(state, worker, result)

  def apply_result(state, %{kind: :prepare_input, event: event}, {:ok, input, memory}) do
    event =
      event |> Map.put(:input, input) |> Map.put(:memory, memory) |> Map.put(:phase, :routing)

    state = Turn.update_current(state, event)
    Input.prepared_input(state, event)
  end

  def apply_result(state, %{kind: :prepare_input, event: event}, {:error, reason}) do
    Callbacks.conversation(state, :handle_result, [:input, {:error, reason}], event)
  end

  def apply_result(state, %{kind: :release_command}, result) do
    if not match?({:ok, _}, result) and result != :ok,
      do: Notifications.emit(state, {:journal_cleanup_error, result})

    state
  end

  def apply_result(state, %{kind: kind, tag: nil, event: event}, result)
      when kind in [:start_activity, :signal_activity, :cancel_activity] do
    if match?({:error, _}, result),
      do:
        Notifications.emit(state, {:activity_command_failed, Turn.event_id(event), kind, result})

    state
  end

  def apply_result(state, %{kind: :remember, event: event}, result) do
    if result != :ok, do: Notifications.emit(state, {:memory_error, Turn.event_id(event), result})
    state
  end

  def apply_result(state, %{kind: :route, event: event}, result) do
    case result do
      {:ok, key, routing} when is_map(routing) ->
        event = %{
          event
          | routing: Map.put(routing, :route_key, key),
            input: Map.get(routing, :input, event.input)
        }

        Entry.route(state, key, event)

      {:unmatched, routing} when is_map(routing) ->
        event = %{event | routing: routing}
        state = Turn.update_current(state, event)
        Callbacks.conversation(state, :handle_flow, [:unmatched, event.input], event)

      {:error, reason} ->
        event = %{event | routing: %{reason: {:classifier_error, reason}}}
        state = Turn.update_current(state, event)
        Callbacks.conversation(state, :handle_flow, [:unmatched, event.input], event)

      other ->
        worker_result(
          state,
          %{kind: :route, event: event},
          {:error, {:invalid_router_result, other}}
        )
    end
  end

  def apply_result(state, %{kind: :delegate_route, event: event}, {:delegated, details}) do
    Notifications.emit(state, {:delegated, Turn.event_id(event), details})
    state
  end

  def apply_result(state, %{kind: :respond, event: event} = worker, {:rendered, text})
      when is_binary(text) do
    command = %Command{kind: :respond, args: [text], opts: Map.get(worker, :opts, [])}

    state =
      Commands.execute(%{state | active_command: Map.get(worker, :command_id)}, command, event)

    %{state | active_command: nil}
  end

  def apply_result(
        state,
        %{kind: kind, tag: tag, event: event} = worker,
        {:pending, data}
      )
      when kind in [:propose, :confirm_pending, :explain_pending, :resume_pending] and
             is_map(data) do
    id = Map.get(worker, :pending_id) || make_pending_id()
    previous = Map.get(state.pending, id, %{})

    pending =
      Map.merge(Map.delete(data, :close_schedule), %{
        id: id,
        kind: :consent,
        status: shown_pending_status(state, worker, id, data),
        revision: Map.get(previous, :revision, 0) + 1,
        shown_at_sequence: state.sequence,
        on_result: Map.get(previous, :on_result, tag),
        explicit_on_result:
          Map.get(previous, :explicit_on_result, Map.get(worker, :explicit_on_result, false)),
        command_id: Map.get(previous, :command_id, Map.get(worker, :command_id)),
        origin: Map.get(previous, :origin, event)
      })

    foreground =
      if pending.status == :foreground,
        do: id,
        else: if(state.foreground == id, do: nil, else: state.foreground)

    state = %{state | pending: Map.put(state.pending, id, pending), foreground: foreground}

    Consent.notify_pending(state, pending, event)

    state
    |> Waits.arm_timer(pending)
    |> Waits.reconcile_close_timers()
    |> Consent.apply_deferred_approval(pending)
  end

  def apply_result(
        state,
        %{kind: :lifecycle_completion} = completion,
        {:pending_lifecycle, result}
      ),
      do: Lifecycle.callback(state, completion, result)

  def apply_result(state, %{tag: tag, event: event} = worker, result) do
    pending = Map.get(state.pending, Map.get(worker, :pending_id))

    state =
      case Map.get(worker, :pending_id) do
        nil ->
          state

        id ->
          # A bridge error leaves the unresolved consent available for retry
          # or explanation. A terminal result resolves it.
          if (match?({:error, _}, result) and pending) && pending.kind == :consent do
            restore_failed_pending(state, worker, pending)
          else
            Waits.delete(state, id)
          end
      end

    origin = if pending, do: pending.origin, else: event

    if match?(%{entry_request: _}, origin) and
         worker.kind in [
           :propose,
           :confirm_pending,
           :reject_pending,
           :resume_pending,
           :explain_pending,
           :delivery,
           :consent_expiry
         ] do
      Entry.complete(state, worker, pending, result)
    else
      Callbacks.conversation(state, :handle_result, [tag, result], event)
    end
  end

  def enter_route(state, key, event) do
    state = Turn.update_current(state, event)
    selected = Map.get(event.routing, :route)

    state =
      if selected do
        state = Entry.track_source(state, selected)
        %{state | current_flow: selected.flow, current_scope: selected.scope}
      else
        state
      end

    state = Navigation.selected(state, selected, event)
    dispatch_flow(state, key, event)
  end

  @spec dispatch_flow(map(), term(), map()) :: map()
  defp dispatch_flow(state, {{{:activity_mount, id}, _flow}, _label} = key, event)
       when not is_nil(state.activity_mount_supervisor) do
    if Enum.any?(ActivityMounts.mounts(state.agent), &(&1.id == id)) do
      command = %Command{kind: :delegate_route, args: [id], opts: [on_result: :delegate]}
      event = %{event | phase: :commands}
      state = state |> Inbox.acquire_result() |> Turn.update_current(event)
      Commands.enqueue(state, [command], event)
    else
      Callbacks.conversation(state, :handle_flow, [key, event.input], event)
    end
  end

  defp dispatch_flow(state, key, event) do
    scope = Keyword.get(state.opts, :runtime_scope)

    if is_nil(scope) or event.routing[:scope] == scope do
      Callbacks.conversation(
        state,
        :handle_flow,
        [ActivityMounts.local_key(key, state.opts), event.input],
        event
      )
    else
      Callbacks.conversation(
        state,
        :handle_result,
        [:delegate, {:error, :activity_mount_route_scope_mismatch}],
        event
      )
    end
  end

  defp shown_pending_status(state, worker, id, data) do
    cond do
      Map.get(worker, :uncertain, false) or state.foreground not in [nil, id] -> :suspended
      not Map.get(worker, :recovered, false) -> :foreground
      live_presentation?(state, data) -> :foreground
      true -> :suspended
    end
  end

  defp live_presentation?(%{gam_reattached: true, managed_owner: owner}, %{
         presentation: %{ref: ref}
       }),
       do: Managed.presentation_ready?(owner, ref)

  defp live_presentation?(_state, _data), do: false

  defp restore_failed_pending(state, worker, pending) do
    previous = Map.get(pending, :previous_status, :suspended)

    status =
      if Map.get(worker, :recovered, false) or pending.status == :uncertain or
           (previous == :foreground and state.foreground != pending.id),
         do: :suspended,
         else: previous

    restored = pending |> Map.put(:status, status) |> Map.delete(:previous_status)
    state = %{state | pending: Map.put(state.pending, pending.id, restored)}

    state
    |> Waits.arm_timer(restored)
    |> Waits.reconcile_close_timers()
    |> close_deferred_pending(worker, restored)
  end

  defp close_deferred_pending(
         state,
         worker,
         %{close_schedule: %{fired: true} = schedule} = pending
       ) do
    if pending.status not in [:resolving, :uncertain] and
         not Map.get(worker, :recovered, false) and not Map.get(worker, :uncertain, false) and
         schedule.deadline <= System.system_time(:millisecond) do
      timer = %{
        id: pending.id,
        schedule_id: schedule.command_id,
        revision: schedule.revision,
        deadline: schedule.deadline,
        reason: schedule.reason,
        policy_ref: schedule.policy_ref
      }

      id = schedule.command_id <> ":after:" <> Map.fetch!(worker, :command_id)
      Lifecycle.timed_close(state, timer, id)
    else
      state
    end
  end

  defp close_deferred_pending(state, _worker, _pending), do: state

  defp make_pending_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
end
