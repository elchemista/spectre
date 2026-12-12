defmodule Spectre.Server.Runtime.Acquisition do
  @moduledoc false
  alias Spectre.Flow.Port, as: FlowPort
  alias Spectre.Server.{ActivityBinding, ActivityMounts, Checkpoint, Command, Context, Tool}
  alias Spectre.Server.GAM.Managed
  alias Spectre.Server.Runtime.Pending

  def normalize(state, returned, dispatch) do
    tool_event =
      if Keyword.has_key?(state.opts, :activity_mount),
        do: %{routing: ActivityMounts.routing(state, dispatch.event)},
        else: dispatch.event

    normalized =
      Enum.map(returned.commands, fn command ->
        command
        |> scope_input_wait(dispatch.event)
        |> then(&Tool.normalize(state, &1, tool_event))
        |> then(&ActivityBinding.authorize(state, &1))
        |> then(fn {normalized, origin} ->
          {ActivityBinding.resolve(state, normalized), origin}
        end)
        |> ActivityMounts.authorize(state)
        |> action_policy(state, returned)
      end)

    commands = Enum.map(normalized, &elem(&1, 0))

    Enum.each(commands, fn command ->
      case Command.validate_internal(command) do
        :ok ->
          :ok

        {:error, reason} ->
          raise ArgumentError, "invalid normalized Server command: #{inspect(reason)}"
      end
    end)

    Pending.validate_stateful_commands!(state, commands, dispatch.event)

    if dispatch.event && returned.commands == [],
      do: raise(ArgumentError, "foreground callback must choose a next step")

    normalized
  end

  def entries(state, normalized, returned, dispatch, extra) do
    Enum.zip(normalized, returned.commands)
    |> Enum.map(fn {{command, origin}, original} ->
      entry =
        Map.merge(
          %{
            command: command,
            event: continuation_event(state, command, dispatch.event),
            execution_started: false,
            explicit_on_result: Keyword.has_key?(original.opts, :on_result)
          },
          extra
        )

      entry = if origin, do: Map.put(entry, :tool_origin, origin), else: entry
      {Spectre.Identity.uuid7(), entry}
    end)
  end

  defp scope_input_wait(%Command{kind: :await_reply, args: [id], opts: opts} = cmd, event) do
    case FlowPort.owner(Pending.flow_route(event)) do
      {installation, scope, _} ->
        if Keyword.get(opts, :foreground, false) do
          %{
            cmd
            | args: [{:flow, installation, scope, id}],
              opts: Keyword.put_new(opts, :on_result, id)
          }
        else
          cmd
        end

      nil ->
        cmd
    end
  end

  defp scope_input_wait(cmd, _event), do: cmd

  defp continuation_event(state, %Command{kind: kind, args: [id]}, event)
       when kind in [:confirm_pending, :reject_pending, :explain_pending, :resume_pending] and
              not is_nil(event),
       do: Pending.inherit_flow_route(event, get_in(state.pending, [id, :origin]))

  defp continuation_event(_state, _command, event), do: event

  @spec action_policy({Command.t(), term()}, map(), Context.t()) :: {Command.t(), term()}
  defp action_policy(
         {%Command{kind: :propose, args: [operation, args]} = command, origin},
         state,
         ctx
       ) do
    action = %{
      operation: operation,
      args: args,
      metadata: Keyword.get(command.opts, :proposal_metadata, %{})
    }

    result =
      if function_exported?(state.server, :handle_action, 2),
        do: state.server.handle_action(action, ctx),
        else: :default

    case result do
      :default ->
        {command, origin}

      :confirm ->
        {put_action_policy(command, %{confirm: true}), origin}

      {:confirm, policy} when is_map(policy) ->
        {put_action_policy(command, Map.put(policy, :confirm, true)), origin}

      {:reject, reason} ->
        case state.gam do
          {Managed, _} ->
            {put_action_policy(command, %{reject: reason}), origin}

          _ ->
            {%Command{
               kind: :tool_rejected,
               args: [{:error, {:action_rejected, reason}}],
               opts: command.opts
             }, origin}
        end

      other ->
        raise ArgumentError, "invalid handle_action return: #{inspect(other)}"
    end
  end

  defp action_policy(command, _state, _ctx), do: command

  @spec put_action_policy(Command.t(), map()) :: Command.t()
  defp put_action_policy(command, policy) do
    if Checkpoint.validate_value(policy) != :ok,
      do: raise(ArgumentError, "handle_action policy must be portable")

    %{command | opts: Keyword.put(command.opts, :action_policy, policy)}
  end

  def validate_tool_state!(state) do
    if map_size(state.tool_bindings) > 0 do
      case Checkpoint.validate_state(state) do
        :ok -> :ok
        {:error, reason} -> raise ArgumentError, "Server state not portable: #{inspect(reason)}"
      end
    end
  end
end
