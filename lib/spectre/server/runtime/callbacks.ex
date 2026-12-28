defmodule Spectre.Server.Runtime.Callbacks do
  @moduledoc false

  # Runs application callbacks with a fresh dispatch token. Validation and
  # outbox acquisition happen before any returned command can execute.
  alias Spectre.Activity.Chat
  alias Spectre.Flow.Port, as: FlowPort

  alias Spectre.Server.{
    ActivityBinding,
    ActivityMounts,
    Checkpoint,
    Command,
    Context,
    Contracts,
    Failure,
    Inbox,
    Runtime
  }

  alias Spectre.Server.Runtime.{
    Acquisition,
    ActivityControl,
    Commands,
    Navigation,
    Notifications,
    Pending,
    Turn
  }

  def conversation(%{activity: %{finishing: true}} = state, _callback, _args, _event), do: state

  def conversation(
        %{activity: %{steps: steps}, max_steps: limit} = state,
        _callback,
        _args,
        _event
      )
      when steps >= limit,
      do: ActivityControl.finish(state, {:failed, :step_limit})

  # A bridge failure can report an uncertain result before admission. Only
  # the original worker retains the request for a possible late result.
  def conversation(state, callback, args, %{entry_request: request} = event) do
    event = Map.delete(event, :entry_request)
    event = if request["action"] == :route, do: %{event | routing: %{}}, else: event
    conversation(state, callback, args, event)
  end

  def conversation(state, callback, args, event) do
    state =
      if state.activity && !state.opts[:activity_mount],
        do: update_in(state.activity.steps, &(&1 + 1)),
        else: state

    event = if event, do: %{event | steps: event.steps + 1}, else: nil
    state = Turn.update_current(state, event)
    {ctx, dispatch} = context(state, event)

    case Failure.capture(fn ->
           prepare_conversation(state, callback, args, event, ctx, dispatch)
           |> prepare_conversation_acquisition(state, dispatch)
         end) do
      {:ok, {:stale_consent, on_result}} ->
        conversation(state, :handle_result, [on_result, {:consent, :stale_input}], event)

      {:ok, prepared} ->
        commit_acquisition(prepared)

      {:error, reason} ->
        quarantine_callback(state, callback, event, reason)
    end
  end

  defp prepare_conversation_acquisition({:stale_consent, _} = stale, _state, _dispatch), do: stale

  defp prepare_conversation_acquisition(returned, state, dispatch),
    do: prepare_acquisition(state, returned, dispatch)

  defp prepare_conversation(state, callback, args, event, ctx, dispatch) do
    if event && event.steps > state.max_steps,
      do: raise(ArgumentError, "Server interaction step limit exceeded")

    if callback == :handle_result do
      [tag, result] = args

      Contracts.validate_result!(callback_owner(state, event), tag, result, %{
        interaction_id: Turn.event_id(event),
        command_id: get_in(state.inbox, [state.processing_result, :worker, :command_id])
      })
    end

    returned = call_conversation(state, callback, args, event, ctx)
    validate_context!(returned, dispatch)

    case Pending.expired_schedule(state, returned.commands) do
      nil -> Pending.prepare_current_conversation(state, returned, event)
      _pending -> returned
    end
  end

  defp call_conversation(_state, :activity_chat, [decision], _event, ctx),
    do: Chat.acquire(decision, ctx)

  defp call_conversation(state, :handle_flow, args, event, ctx) do
    route = Pending.flow_route(event)

    case FlowPort.owner(route) do
      {_, _, module} -> module.handle_flow(route.label, ctx.input, ctx)
      nil -> apply(state.server, :handle_flow, args ++ [ctx])
    end
  end

  defp call_conversation(state, :handle_result, [tag, result], event, ctx) do
    module = callback_owner(state, event)

    if function_exported?(module, :handle_result, 3),
      do: module.handle_result(tag, result, ctx),
      else: Spectre.Server.default_result(tag, result, ctx)
  end

  defp call_conversation(state, callback, args, _event, ctx),
    do: apply(state.server, callback, args ++ [ctx])

  defp callback_owner(state, event) do
    case FlowPort.owner(Pending.flow_route(event)) do
      {_, _, module} -> module
      nil -> state.server
    end
  end

  defp quarantine_callback(state, callback, event, reason) do
    state =
      if state.activity,
        do: ActivityControl.finish(state, {:failed, :activity_callback_failed}),
        else: state

    state = discard_quarantined_following(state)
    {state, failure} = Failure.quarantine(state, callback, event, reason)

    state =
      if event, do: Turn.update_current(state, Map.put(event, :phase, :commands)), else: state

    state = Checkpoint.save(state)
    Notifications.emit(state, {:callback_error, Turn.event_id(event), callback, reason})
    state |> callback_error_handler(failure, event) |> drain_released_commands()
  end

  defp discard_quarantined_following(state) do
    case Map.get(state.inbox, state.processing_result) do
      %{worker: %{kind: :lifecycle_completion}, result: {:pending_lifecycle, result}} = entry ->
        Inbox.release_lifecycle_following(state, %{
          entry
          | result: {:pending_lifecycle, Map.put(result, :status, :ignored)}
        })

      _ ->
        state
    end
  end

  defp drain_released_commands(state) do
    entries = state.released_commands
    Commands.execute_entries(%{state | released_commands: []}, entries)
  end

  defp callback_error_handler(state, failure, event) do
    attempts =
      Enum.count(state.dead_letters, fn {_id, entry} ->
        if is_nil(failure.interaction),
          do: entry.id == failure.id,
          else: entry.interaction == failure.interaction
      end)

    if attempts <= Keyword.get(state.opts, :max_callback_error_attempts, 1) do
      dispatch_error_handler(state, failure, event, Keyword.get(state.opts, :on_callback_error))
    else
      state
    end
  end

  defp dispatch_error_handler(state, failure, event, {module, function})
       when is_atom(module) and is_atom(function),
       do: invoke_error_handler(state, failure, event, module, function)

  defp dispatch_error_handler(state, _failure, _event, nil), do: state

  defp dispatch_error_handler(state, failure, _event, _invalid) do
    Notifications.emit(state, {:callback_error_handler_failed, failure.id, :invalid_handler})
    state
  end

  defp invoke_error_handler(state, failure, event, module, function) do
    {ctx, dispatch} = context(state, event)

    result =
      Failure.capture(fn ->
        returned = apply(module, function, [failure, ctx])
        validate_context!(returned, dispatch)
        Pending.validate_stateful_commands!(state, returned.commands, event)
        prepare_acquisition(state, returned, dispatch)
      end)

    case result do
      {:ok, prepared} ->
        commit_acquisition(prepared)

      {:error, reason} ->
        Notifications.emit(state, {:callback_error_handler_failed, failure.id, reason})
        state
    end
  end

  def delegate_otp(callback, args, state) do
    {ctx, dispatch} = context(state, nil)
    result = apply(state.server, callback, args ++ [ctx])

    case result do
      {:reply, reply, returned} ->
        {:reply, reply, acquire(state, returned, dispatch) |> Turn.finish()}

      {:reply, reply, returned, action} ->
        {:reply, reply, acquire(state, returned, dispatch) |> Turn.finish(), otp_action(action)}

      {:noreply, returned} ->
        {:noreply, acquire(state, returned, dispatch) |> Turn.finish()}

      {:noreply, returned, action} ->
        {:noreply, acquire(state, returned, dispatch) |> Turn.finish(), otp_action(action)}

      {:stop, reason, returned} ->
        {:stop, reason, acquire(state, returned, dispatch)}

      {:stop, reason, reply, returned} ->
        {:stop, reason, reply, acquire(state, returned, dispatch)}

      other ->
        raise ArgumentError, "invalid #{callback} return: #{inspect(other)}"
    end
  end

  def otp_action({:continue, value}), do: {:continue, {Runtime, value}}
  def otp_action(:hibernate), do: :hibernate
  def otp_action(:infinity), do: :infinity
  def otp_action(n) when is_integer(n) and n >= 0, do: n
  def otp_action(other), do: raise(ArgumentError, "invalid OTP action: #{inspect(other)}")

  def context(state, event) do
    token = make_ref()

    ctx = %Context{
      agent: state.agent,
      chat_summary: state[:chat_summary],
      session: state.submission_epoch,
      assigns: state.assigns,
      private: state.private,
      identity: state.identity,
      activity_mount: Keyword.get(state.opts, :activity_mount),
      activity: ActivityBinding.public(state),
      interaction: if(event, do: event.id),
      input: if(event, do: event.input),
      routing: ActivityMounts.routing(state, event),
      navigation: Navigation.view(state, event),
      memory: if(event, do: Map.get(event, :memory)),
      pending: Map.get(state.pending, state.foreground),
      pending_by_id: state.pending,
      dispatch_token: token
    }

    {ctx, %{token: token, event: event}}
  end

  def validate_context!(
        %Context{dispatch_token: token, assigns: assigns, private: private, commands: commands},
        %{
          token: token
        }
      )
      when is_map(assigns) and is_map(private) and is_list(commands) do
    Enum.each(commands, fn command ->
      case Command.validate(command) do
        :ok -> :ok
        {:error, reason} -> raise ArgumentError, "invalid Server command: #{inspect(reason)}"
      end
    end)
  end

  def validate_context!(_, _), do: raise(ArgumentError, "invalid or stale Server context")

  defp acquire(state, returned, dispatch),
    do: state |> prepare_acquisition(returned, dispatch) |> commit_acquisition()

  def prepare_acquisition(state, returned, dispatch) do
    validate_context!(returned, dispatch)
    Contracts.validate_assigns!(state.server, returned.assigns)

    Contracts.validate_commands!(
      callback_owner(state, dispatch.event),
      returned.commands
    )

    case Pending.expired_schedule(state, returned.commands) do
      nil ->
        prepare_acquisition_commands(state, returned, dispatch, %{})

      pending ->
        command = %Command{
          kind: :close_pending,
          args: [pending.id],
          opts: [
            reason: pending.close_schedule.reason,
            if_revision: Map.get(pending, :revision, 1),
            if_schedule: pending.close_schedule.command_id
          ]
        }

        prepare_acquisition_commands(state, %{returned | commands: [command]}, dispatch, %{
          expiry_result: pending.on_result,
          policy_closed: true
        })
    end
  end

  defp prepare_acquisition_commands(state, returned, dispatch, extra) do
    normalized = Acquisition.normalize(state, returned, dispatch)
    state = %{state | assigns: returned.assigns, private: returned.private}

    state =
      if dispatch.event,
        do: Turn.update_current(state, Map.put(dispatch.event, :phase, :commands)),
        else: state

    state = Inbox.acquire_result(state)
    released = state.released_commands
    state = %{state | released_commands: []}

    entries = Acquisition.entries(state, normalized, returned, dispatch, extra)
    state = %{state | outbox: Map.merge(state.outbox, Map.new(entries))}
    Acquisition.validate_tool_state!(state)
    {:prepared, state, entries ++ released}
  end

  def commit_acquisition({:prepared, state, entries}),
    do: Commands.execute_entries(Checkpoint.save(state), entries)
end
