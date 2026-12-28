defmodule Spectre.Server.Runtime.Commands do
  @moduledoc false

  # Executes acquired outbox entries in order. Checkpoint the start of an
  # irreversible command before dispatch and preserve outstanding continuations.
  alias ExGAM.Canonical.Value

  alias Spectre.Server.{
    ActivityBinding,
    ActivityMounts,
    Checkpoint,
    Command,
    PendingLifecycle,
    Runtime,
    Services,
    Tool
  }

  alias Spectre.Server.Runtime.{
    ActivityControl,
    Entry,
    Input,
    Lifecycle,
    Navigation,
    Notifications,
    Outbox,
    Pending,
    Reconciliation,
    Results,
    Transitions,
    Turn,
    Waits,
    Workers
  }

  def resolve_input_wait(state, id, input, event) do
    command = %Command{kind: :resolve_await, args: [id, {:ok, %{input | raw: nil}}]}
    execute(state, command, event)
  end

  def execute(state, %Command{kind: :navigate, args: [move], opts: opts}, event),
    do: Navigation.execute(state, move, opts, event)

  def execute(state, %Command{kind: :no_response}, _event), do: state

  def execute(state, %Command{kind: :respond, args: [content], opts: opts}, event)
      when is_atom(content) do
    Workers.start(
      state,
      :respond,
      Keyword.get(opts, :on_result, :respond),
      event,
      opts,
      fn state ->
        Services.respond(content, Workers.service_context(state, event), opts)
      end
    )
  end

  def execute(state, %Command{kind: :respond, args: [content], opts: opts}, event) do
    Notifications.emit(
      state,
      {:response, Turn.event_id(event), content,
       if(Keyword.get(state.opts, :checkpoint),
         do: Keyword.put_new(opts, :message_id, state.active_command),
         else: opts
       )}
    )

    history =
      Enum.map(state.history, fn turn ->
        if turn.id == Turn.event_id(event),
          do: Map.update!(turn, :assistant, &(&1 <> to_string(content))),
          else: turn
      end)

    state = %{state | history: history}

    if event do
      text =
        case Enum.find(history, &(&1.id == event.id)) do
          nil -> content
          turn -> turn.assistant
        end

      %{state | memory_dirty: Map.put(state.memory_dirty, event.id, %{event: event, text: text})}
    else
      state
    end
  end

  def execute(state, %Command{kind: kind, args: args, opts: opts}, event)
      when kind in [:generate, :classify, :propose, :call_actor, :delegate, :delegate_route] do
    Workers.start(state, kind, Keyword.get(opts, :on_result, kind), event, opts, fn state ->
      run_command(state, kind, args, opts, event)
    end)
  end

  def execute(
        %{activity: %{revision: rev}} = state,
        %Command{kind: :message_parent, args: [payload]},
        _event
      ) do
    ActivityBinding.report(state, {:message, rev, state.active_command, payload})
    state
  end

  def execute(state, %Command{kind: :start_activity, args: [type, args], opts: opts}, event) do
    state = ActivityBinding.connect(state, :start)

    Workers.start(state, :start_activity, opts[:on_result], event, opts, fn state ->
      ActivityBinding.start(state, type, args, opts)
    end)
  end

  def execute(state, %Command{kind: kind, args: [target | args], opts: opts}, event)
      when kind in [:signal_activity, :cancel_activity] do
    state = ActivityBinding.connect(state, :existing)
    action = if kind == :signal_activity, do: {:signal, hd(args)}, else: :cancel

    Workers.start(state, kind, opts[:on_result], event, opts, fn state ->
      ActivityBinding.control(state, target, action, opts)
    end)
  end

  def execute(state, %Command{kind: kind, args: [value]}, _event)
      when kind in [:complete_activity, :fail_activity] do
    status = if kind == :complete_activity, do: :completed, else: :failed
    ActivityControl.finish(state, {status, value})
  end

  def execute(state, %Command{kind: :tool_call, args: [identity, args], opts: opts}, event) do
    Workers.start(
      state,
      :tool_call,
      Keyword.fetch!(opts, :on_result),
      event,
      opts,
      fn state ->
        Tool.invoke(state, identity, args, Workers.service_context(state, event))
      end,
      tool_identity: identity
    )
  end

  def execute(state, %Command{kind: :tool_rejected, args: [result], opts: opts}, event) do
    worker = %{
      kind: :tool_rejected,
      tag: Keyword.fetch!(opts, :on_result),
      event: event,
      command_id: state.active_command
    }

    Results.receive_result(state, worker, result)
  end

  def execute(state, %Command{kind: :await_reply, args: [id], opts: opts}, event) do
    if Map.has_key?(state.pending, id), do: raise(ArgumentError, "duplicate pending id")
    timeout = Keyword.get(opts, :timeout, 30_000)

    pending = %{
      id: id,
      kind: :reply,
      status: if(Keyword.get(opts, :foreground, false), do: :foreground, else: :background),
      origin: event,
      on_result: Keyword.get(opts, :on_result, id),
      explicit_on_result: Keyword.has_key?(opts, :on_result),
      deadline:
        if(timeout == :infinity, do: nil, else: System.system_time(:millisecond) + timeout)
    }

    pending = Waits.configure_input_wait(state, pending, opts, event)

    ref = make_ref()

    timer =
      if timeout == :infinity,
        do: nil,
        else: Process.send_after(self(), {Runtime, ref, :timeout}, timeout)

    worker = %{
      kind: :await_reply,
      pid: nil,
      monitor: nil,
      timer: timer,
      tag: pending.on_result,
      explicit_on_result: pending.explicit_on_result,
      event: event,
      pending_id: id,
      command_id: state.active_command,
      input_wait: Map.has_key?(pending, :input_wait)
    }

    state = %{
      state
      | pending: Map.put(state.pending, id, pending),
        foreground: if(pending.status == :foreground, do: id, else: state.foreground),
        workers: Map.put(state.workers, ref, worker)
    }

    Waits.publish_input_wait(state, pending)
  end

  def execute(state, %Command{kind: :resolve_await, args: [id, result]}, event) do
    case Enum.find(state.workers, fn {_ref, worker} ->
           worker.kind == :await_reply and worker.pending_id == id
         end) do
      nil ->
        state

      {ref, worker} ->
        Workers.cancel_timer(worker.timer)
        state = %{state | workers: Map.delete(state.workers, ref)}

        worker =
          if event,
            do: %{worker | event: Pending.inherit_flow_route(event, worker.event)},
            else: worker

        Results.receive_result(state, worker, result)
    end
  end

  def execute(state, %Command{kind: :route_current_input, opts: opts}, event) do
    state =
      case Keyword.get(opts, :suspend) do
        nil -> state
        id -> Waits.suspend(state, id)
      end

    if opts[:lifecycle_interrupt], do: state, else: Input.route(state, event)
  end

  def execute(state, %Command{kind: :dispatch_interrupt}, event),
    do:
      Transitions.apply_result(
        state,
        %{kind: :route, event: event},
        {:ok, event.routing.route_key, event.routing}
      )

  def execute(state, %Command{kind: kind, args: [id], opts: opts}, event)
      when kind in [:confirm_pending, :reject_pending, :explain_pending, :resume_pending] do
    pending = Map.fetch!(state.pending, id)

    if kind == :resume_pending and pending.kind == :reply do
      %{
        state
        | pending: Map.put(state.pending, id, %{pending | status: :foreground}),
          foreground: id
      }
    else
      locked =
        pending |> Map.put(:previous_status, pending.status) |> Map.put(:status, :resolving)

      state = %{state | pending: Map.put(state.pending, id, locked)}

      Workers.start(
        state,
        kind,
        pending.on_result,
        event,
        opts,
        fn state -> run_pending(state, kind, pending, event, opts) end,
        pending_id: id
      )
    end
  end

  defp run_command(state, :delegate, [id, input], _opts, _event),
    do:
      ActivityMounts.dispatch(
        state.activity_mount_supervisor,
        id,
        state.active_command,
        input,
        nil
      )

  defp run_command(state, :delegate_route, [id], _opts, event) do
    dispatch = %{
      key: event.routing.route_key,
      parent_control: state.control,
      routing: event.routing,
      memory: Map.get(event, :memory),
      received_at: event.received_at
    }

    ActivityMounts.dispatch(
      state.activity_mount_supervisor,
      id,
      state.active_command,
      event.input,
      dispatch
    )
  end

  defp run_command(_state, :call_actor, [actor, request], opts, _event) do
    GenServer.call(actor, request, Keyword.get(opts, :timeout, 30_000))
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, reason -> {:error, {:actor_exit, reason}}
  end

  defp run_command(state, :propose, [operation, args], opts, event) do
    context =
      state
      |> Workers.service_context(event)
      |> Entry.context(event, operation)
      |> Map.put(:external_submission, Keyword.get(opts, :external_submission))

    Workers.bridge(state, :propose, [operation, args, context, opts])
  end

  defp run_command(state, kind, [value], opts, event) do
    request =
      case kind do
        :generate ->
          %{
            prompt: value,
            input: Keyword.get(opts, :input, if(event, do: event.input)),
            planning: Keyword.get(opts, :planning, false),
            stream: Keyword.get(opts, :stream, false),
            preview: Keyword.get(opts, :preview, :auto),
            assigns: Keyword.get(opts, :assigns, %{})
          }

        :classify ->
          %{
            input: value,
            choices: Keyword.get(opts, :choices),
            context: Keyword.get(opts, :context)
          }
      end

    binding = Map.get(state.services, kind, Services)
    context = Workers.service_context(state, event)

    if kind == :generate and Keyword.has_key?(opts, :navigation) do
      {decoder, opts} = Keyword.pop!(opts, :navigation)

      Navigation.generate(state, event, request, decoder, fn request ->
        opts = opts |> Keyword.put(:preview, :off) |> Keyword.put(:assigns, request.assigns)
        Workers.invoke(binding, :generate, [request, context, opts])
      end)
    else
      Workers.invoke(binding, kind, [request, context, opts])
    end
  end

  defp run_pending(state, kind, pending, event, opts) do
    action =
      Map.fetch!(
        %{
          confirm_pending: :confirm,
          reject_pending: :reject,
          explain_pending: :explain,
          resume_pending: :resume
        },
        kind
      )

    Workers.bridge(state, action, [
      pending,
      if(event, do: event.input),
      Map.merge(Workers.service_context(state, event), %{
        consent_proof: if(event, do: Map.get(event, :consent_proof)),
        consent_source_digest: if(event, do: Map.get(event, :consent_source_digest))
      }),
      opts
    ])
  end

  def expire_pending(state, id, revision) do
    case Map.get(state.pending, id) do
      %{status: status} when status in [:resolving, :uncertain] ->
        state

      %{kind: :consent, expires_at: deadline} = pending when is_integer(deadline) ->
        if Map.get(pending, :revision, 1) == revision and
             deadline <= System.system_time(:millisecond) do
          expire_current_pending(state, pending, revision)
        else
          state
        end

      _ ->
        state
    end
  end

  defp expire_current_pending(state, pending, revision) do
    if PendingLifecycle.configured?(state) do
      command = %Command{
        kind: :close_pending,
        args: [pending.id],
        opts: [reason: :consent_expired, if_revision: revision]
      }

      enqueue(state, [command], pending.origin, %{
        expiry_result: pending.on_result
      })
    else
      worker = %{
        kind: :consent_expiry,
        tag: pending.on_result,
        event: pending.origin,
        pending_id: pending.id
      }

      event_id = "consent-expired:" <> Value.digest!({pending.id, revision})
      Results.receive_result(state, worker, {:consent, :expired}, event_id)
    end
  end

  def execute_entry(state, id, %{tool_contract_changed: true} = entry),
    do: Reconciliation.changed_tool(state, id, entry)

  def execute_entry(state, id, entry) do
    if Lifecycle.entry?(state, entry),
      do: Lifecycle.execute_entry(state, id, entry),
      else: execute_regular_entry(state, id, entry)
  end

  def enqueue(state, commands, event, extra \\ %{}) do
    entries =
      Enum.map(commands, fn command ->
        {Spectre.Identity.uuid7(),
         Map.merge(%{command: command, event: event, execution_started: false}, extra)}
      end)

    state = %{state | outbox: Map.merge(state.outbox, Map.new(entries))} |> Checkpoint.save()
    execute_entries(state, entries)
  end

  def execute_entries(%{activity: %{finishing: true}} = state, _entries), do: state
  def execute_entries(state, []), do: state

  def execute_entries(state, [{id, entry} | remaining]) do
    case Pending.expired_schedule(state, [entry.command]) do
      nil ->
        execute_current_entry(state, id, entry, remaining)

      pending ->
        ids = [id | Enum.map(remaining, &elem(&1, 0))]
        state = %{state | outbox: Map.drop(state.outbox, ids)} |> Checkpoint.save()

        command = %Command{
          kind: :close_pending,
          args: [pending.id],
          opts: [
            reason: :deadline_elapsed,
            if_revision: Map.get(pending, :revision, 1),
            if_schedule: pending.close_schedule.command_id
          ]
        }

        enqueue(state, [command], entry.event, %{
          expiry_result: pending.on_result,
          policy_closed: true
        })
    end
  end

  defp execute_current_entry(state, id, entry, remaining) do
    if Lifecycle.entry?(state, entry) do
      {state, entry} = Lifecycle.block_following(state, id, entry, remaining)
      Lifecycle.execute_entry(state, id, entry)
    else
      state = execute_entry(state, id, entry)
      execute_entries(state, remaining)
    end
  end

  defp execute_regular_entry(state, id, entry) do
    if domain_reset_command?(state, id) do
      state
    else
      state = mark_execution_started(state, id, entry)

      if domain_reset_command?(state, id),
        do: state,
        else: execute_acquired_entry(state, id, entry)
    end
  end

  defp domain_reset_command?(state, id),
    do: match?(%{blocked_by: {:domain_reset, _}}, Map.get(state.outbox, id))

  defp execute_acquired_entry(state, id, entry) do
    state = execute(%{state | active_command: id}, entry.command, entry.event)

    outstanding? =
      Enum.any?(state.workers, fn {_ref, worker} -> Map.get(worker, :command_id) == id end)

    state = %{state | active_command: nil}

    if outstanding?,
      do: state,
      else: %{state | outbox: Map.delete(state.outbox, id)} |> Checkpoint.save()
  end

  defp mark_execution_started(state, id, entry) do
    if (Outbox.governed?(entry.command.kind) and not local_reply_resume?(state, entry)) or
         Tool.never?(entry.command) or
         entry.command.kind in [:delegate, :delegate_route, :start_activity] do
      entry = Map.put(entry, :execution_started, true)
      %{state | outbox: Map.put(state.outbox, id, entry)} |> Checkpoint.save()
    else
      state
    end
  end

  def local_reply_resume?(state, %{command: %{kind: :resume_pending, args: [id]}}),
    do: match?(%{kind: :reply}, Map.get(state.pending, id))

  def local_reply_resume?(_state, _entry), do: false
end
