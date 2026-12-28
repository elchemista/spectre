defmodule Spectre.Server.Runtime.Input do
  @moduledoc false

  # Admits, routes and cancels input on the conversation owner.
  # Routing work runs under monitors and returns through the Runtime mailbox.
  alias Spectre.Activity.Chat

  alias Spectre.Server.{
    Activities,
    ActivityBinding,
    Checkpoint,
    Inbox,
    InputWait,
    Memory,
    Metrics,
    PreRoute,
    Router,
    Runtime
  }

  alias Spectre.Server.Runtime.{
    Callbacks,
    Commands,
    Navigation,
    Notifications,
    Pending,
    Results,
    Transitions,
    Turn,
    Waits,
    Workers
  }

  def accept(state, input, dispatch, invocation, target, proof \\ nil) do
    queued? = not :queue.is_empty(state.queue)
    busy? = not is_nil(state.current) or Waits.resolving_pending?(state)
    waiting? = busy? or queued?

    if waiting? and :queue.len(state.queue) >= state.queue_limit do
      Metrics.queue(state, :rejected)
      {:reply, {:error, :busy}, state}
    else
      event =
        input_event(state, input, dispatch, invocation)
        |> target_input(target)
        |> Map.put(:consent_proof, proof)
        |> Map.put(
          :consent_source_digest,
          consent_source_digest(proof, input.text)
        )

      acquire_input_event(state, event, invocation, waiting?, queued? and not busy?)
    end
  end

  defp target_input(event, pending), do: Map.put(event, :target_pending, pending)

  defp acquire_input_event(state, event, invocation, waiting?, pump?) do
    case bind_consent_event(state, event) do
      :ok ->
        state = %{state | sequence: state.sequence + 1}

        state =
          if invocation, do: Inbox.mark_seen(state, "activity_mount:" <> invocation), else: state

        state =
          if waiting?,
            do: %{state | queue: :queue.in(event, state.queue)},
            else: begin_input(state, event)

        Metrics.queue(state, if(waiting?, do: :queued, else: :accepted))
        if pump?, do: send(self(), {Runtime, state.control, :pump})
        {:reply, {:ok, event.id}, Checkpoint.save(state)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp bind_consent_event(%{managed_hosted: true} = state, %{id: id, consent_proof: proof})
       when is_binary(proof),
       do: Workers.managed_call(state, :bind_consent_event, [proof, id])

  defp bind_consent_event(_state, _event), do: :ok

  defp consent_source_digest(nil, _text), do: nil

  defp consent_source_digest(_proof, text),
    do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  @spec accept_relay(map(), term(), keyword(), binary() | nil) :: tuple()
  def accept_relay(state, value, opts, proof) do
    input = Spectre.Input.new(value)

    with :ok <- Spectre.Input.validate(input),
         :ok <- Pending.validate_input_options(opts),
         :ok <- Pending.validate_pending_target(state, Keyword.get(opts, :pending)) do
      accept(state, input, nil, nil, Keyword.get(opts, :pending), proof)
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @spec input_event(map(), Spectre.Input.t(), map() | nil, binary() | nil) :: map()
  defp input_event(state, input, dispatch, invocation) do
    id = invocation || Spectre.Identity.uuid7()

    event = %{
      id: id,
      input: input,
      routing: %{},
      steps: 0,
      phase: :preparing,
      sequence: state.sequence + 1,
      received_at: System.system_time(:millisecond)
    }

    event =
      if is_map(dispatch),
        do:
          event
          |> Map.put(:activity_mount_dispatch, dispatch.key)
          |> Map.put(:entry_checked, checked_by_parent?(state, dispatch))
          |> Map.put(:routing, dispatch.routing)
          |> Map.put(:memory, Map.get(dispatch, :memory))
          |> Map.put(:received_at, Map.get(dispatch, :received_at, event.received_at)),
        else: event

    if invocation, do: Map.put(event, :delegated, true), else: event
  end

  defp checked_by_parent?(state, %{parent_control: token}) when is_reference(token),
    do: match?({_, ^token}, state.opts[:activity_mount_parent])

  defp checked_by_parent?(_, _), do: false

  # A checkpoint made before direct delivery can still contain an addressed answer.
  defp begin_input(state, %{target_activity: _} = event), do: prepared_input(state, event)

  defp begin_input(state, event) do
    history = state.history ++ [%{id: event.id, user: event.input.text, assistant: ""}]
    Metrics.emit(state, [:turn, :start], %{queued: :queue.len(state.queue)}, %{})

    state
    |> Map.merge(%{
      current: event,
      history: history,
      turn_started_at: Metrics.now()
    })
    |> start_input_preparation(event)
  end

  # Entries over the limit stay in the checkpointed history until their fold
  # finishes. A restart or cancellation can then fold them again.
  defp evicted(state) do
    limit = Keyword.get(state.opts, :history_limit, 50)
    Enum.take(state.history, max(length(state.history) - limit, 0))
  end

  defp summarizer(state) do
    if Keyword.get(state.opts, :history_limit, 50) > 0 and
         function_exported?(state.agent, :__spectre_config__, 0),
       do: state.agent.__spectre_config__()[:history_summary]
  end

  defp start_summary(state, event, evicted, summarizer) do
    current = Map.get(state, :chat_summary)
    opts = [evicted: Enum.map(evicted, & &1.id)]

    Workers.start(state, :summarize, nil, event, opts, fn _state ->
      summarize(summarizer, current, evicted)
    end)
  end

  defp summarize(summarizer, current, evicted) do
    result =
      case summarizer do
        {module, function} -> apply(module, function, [current, evicted])
        fun when is_function(fun, 2) -> fun.(current, evicted)
      end

    if is_binary(result) and String.valid?(result),
      do: {:ok, result},
      else: {:error, :invalid_chat_summary}
  catch
    _, _ -> {:error, :chat_summary_failed}
  end

  @doc false
  def summarized(state, %{event: event, opts: opts}, result) do
    evicted = Keyword.fetch!(opts, :evicted)

    summary =
      case result do
        {:ok, summary} -> summary
        _ -> Map.get(state, :chat_summary)
      end

    state
    |> Map.merge(%{
      history: Enum.reject(state.history, &(&1.id in evicted)),
      chat_summary: summary
    })
    |> prepare_input(event)
  end

  def prepared_input(state, %{activity_mount_dispatch: key} = event) do
    Transitions.apply_result(state, %{kind: :route, event: event}, {:ok, key, event.routing})
  end

  def prepared_input(state, %{delegated: true} = event), do: route(state, event)

  def prepared_input(state, %{target_activity: _} = event),
    do: dispatch_focused_input(state, event) |> Turn.finish()

  def prepared_input(state, %{target_pending: {_id, _revision} = target} = event) do
    if InputWait.find(state.pending, target),
      do: prepare_interrupt(state, event),
      else: after_interrupt(state, event)
  end

  def prepared_input(state, event), do: prepare_interrupt(state, event)

  defp prepare_interrupt(state, event) do
    Workers.start(state, :interrupt, nil, event, [], fn state ->
      PreRoute.interrupt(
        state.agent,
        event.input,
        Workers.service_context(state, event)
      )
    end)
  end

  def after_interrupt(state, event) do
    case Pending.validate_pending_target(state, Map.get(event, :target_pending)) do
      :ok ->
        dispatch_pending_input(state, event)

      {:error, :stale_pending} ->
        Callbacks.conversation(state, :handle_result, [:pending, {:consent, :stale_input}], event)
        |> Turn.finish()
    end
  end

  @spec dispatch_pending_input(map(), map()) :: map()
  defp dispatch_pending_input(state, event) do
    result =
      case InputWait.find(state.pending, Map.get(event, :target_pending)) do
        %{id: id} -> Commands.resolve_input_wait(state, id, event.input, event)
        nil -> dispatch_focused_input(state, event)
      end

    Turn.finish(result)
  end

  defp dispatch_focused_input(state, %{target_activity: target} = event) do
    case relay_activity_input(state, target, event.input) do
      :ok -> :ok
      error -> Notifications.emit(state, {:activity_input_error, event.id, error})
    end

    state
  end

  defp dispatch_focused_input(state, event) do
    case Map.get(state.pending, state.foreground) do
      nil ->
        case relay_activity_input(state, nil, event.input) do
          :ok ->
            state

          :unmatched ->
            route(state, event)

          error ->
            Notifications.emit(state, {:activity_input_error, event.id, error})
            state
        end

      %{id: id, input_wait: %{accept: accept} = wait} ->
        if InputWait.live?(wait) and InputWait.matches?(accept, event.input.text),
          do: Commands.resolve_input_wait(state, id, event.input, event),
          else: state |> Waits.suspend(id) |> route(event)

      pending ->
        event =
          Map.put(event, :pending_snapshot, %{
            id: pending.id,
            revision: Map.get(pending, :revision, 1)
          })

        Callbacks.conversation(state, :handle_pending, [pending, event.input], event)
    end
  end

  defp relay_activity_input(%{activity: %{}}, nil, _input), do: :unmatched

  defp relay_activity_input(state, target, input) do
    case ActivityBinding.owner(state, :existing) do
      {:ok, {owner, _}} -> Activities.input(owner, target, input)
      _ -> :unmatched
    end
  end

  def route(state, %{pre_route_done: true} = event) do
    Workers.start(state, :route, nil, event, [], fn state ->
      {flow, scope, path} = Navigation.preference(state, event)

      opts =
        [
          assigns: state.assigns,
          runtime_scope: Keyword.get(state.opts, :runtime_scope),
          current_flow: flow,
          current_scope: scope,
          state_data: %{
            chat_history: Enum.reject(state.history, &(&1.id == event.id)),
            chat_summary: state[:chat_summary]
          },
          stack_runtime: Keyword.get(state.opts, :stack_runtime)
        ] ++ Keyword.take(state.opts, [:telemetry_handler])

      opts = if path, do: Keyword.put(opts, :current_flow_path, path), else: opts

      case Map.get(state.services, :router) do
        nil -> Router.route(state.agent, event.input, opts)
        binding -> Workers.invoke(binding, :route, [state.agent, event.input, opts])
      end
    end)
  end

  def route(state, event) do
    Workers.start(state, :pre_route, nil, event, [], fn state ->
      context = Workers.service_context(state, event)

      case Chat.interpret(state, event, context) do
        :cont -> PreRoute.handle(state.agent, event.input, context)
        action -> {:activity_chat, action}
      end
    end)
  end

  def pump(%{current: nil} = state) do
    if Waits.resolving_pending?(state), do: state, else: pump_next(state)
  end

  def pump(state), do: state

  defp pump_next(state) do
    case :queue.out(state.queue) do
      {:empty, _} ->
        state

      {{:value, event}, queue} ->
        state = %{state | queue: queue}
        Metrics.queue(state, :dequeued)
        begin_input(state, event)
    end
  end

  def cancel_current(state) do
    id = Turn.event_id(state.current)

    {cancelled, keep} =
      Enum.split_with(state.workers, fn {_ref, worker} ->
        not is_nil(id) and Turn.event_id(worker.event) == id and
          worker.kind not in [
            :propose,
            :confirm_pending,
            :explain_pending,
            :resume_pending,
            :pending_lifecycle,
            :remember
          ]
      end)

    keep =
      Enum.map(keep, fn {ref, worker} ->
        {ref,
         if(Turn.event_id(worker.event) == id, do: Map.put(worker, :detached, true), else: worker)}
      end)

    Enum.each(cancelled, fn {_, worker} = entry ->
      Metrics.stop_worker(state, worker, :cancelled)
      stop_cancelled_worker(entry)
    end)

    Notifications.emit(state, {:cancelled, id})

    outbox =
      Enum.reduce(cancelled, state.outbox, fn {_ref, worker}, acc ->
        if match?(%{tool_identity: %{retry: :never}}, worker),
          do: acc,
          else: Map.delete(acc, Map.get(worker, :command_id))
      end)

    state =
      Enum.reduce(cancelled, state, fn {_ref, worker}, state ->
        if worker.kind == :await_reply, do: Waits.delete(state, worker.pending_id), else: state
      end)

    state = %{state | workers: Map.new(keep), outbox: outbox} |> Checkpoint.save()

    Enum.reduce(cancelled, state, fn {_ref, worker}, current ->
      case worker do
        %{tool_identity: %{retry: :never}} ->
          Results.receive_result(current, worker, Results.tool_failure(worker, :cancelled))

        _ ->
          current
      end
    end)
  end

  defp stop_cancelled_worker({_ref, worker}) do
    if worker.pid, do: Process.exit(worker.pid, :kill)
    if worker.monitor, do: Process.demonitor(worker.monitor, [:flush])
    Workers.cancel_timer(worker.timer)
  end

  def start_input_preparation(state, %{target_activity: _} = event),
    do: prepared_input(state, event)

  def start_input_preparation(state, event) do
    case {evicted(state), summarizer(state)} do
      {[], _} ->
        prepare_input(state, event)

      {evicted, nil} ->
        state = %{state | history: Enum.drop(state.history, length(evicted))}

        state =
          if state.history == [], do: Map.put(state, :chat_summary, nil), else: state

        prepare_input(state, event)

      {evicted, summarizer} ->
        start_summary(state, event, evicted, summarizer)
    end
  end

  # A preselected mount can reply synchronously, with no worker left to finish its turn.
  defp prepare_input(state, %{activity_mount_dispatch: _} = event),
    do: prepared_input(state, event) |> Turn.finish()

  defp prepare_input(state, event) do
    Workers.start(state, :prepare_input, nil, event, [], fn state ->
      prepare_input_result(state, event)
    end)
  end

  defp prepare_input_result(state, event) do
    with {:ok, input} <- Router.prepare_input(state.agent, event.input),
         {:ok, memory} <-
           Memory.recall(
             state.agent,
             input,
             Workers.service_context(state, event),
             []
           ) do
      {:ok, input, memory}
    end
  end
end
