defmodule Spectre.Activity.Chat do
  @moduledoc """
  Stack service for interpreting conversation turns as Activity commands.
  The provider runs in a worker. The Root validates and acquires its decision
  through the same command path as an application callback.
  """
  alias Spectre.Server
  alias Spectre.Server.Activities
  alias Spectre.Server.ActivityBinding

  @type decision ::
          :cont
          | {:reply, String.t()}
          | {:start, Server.activity_type(), map(), keyword()}
          | {:signal, binary(), term(), keyword()}
          | {:cancel, binary(), keyword()}
          | {:restart, binary()}

  @callback interpret(Spectre.Input.t(), [map()], [map()], keyword()) :: decision()

  @doc false
  def interpret(%{activity: nil} = state, event, %{activity_mount: nil} = context) do
    config = state.agent.__spectre_config__()

    case Map.get(Keyword.get(config, :integration_services, %{}), __MODULE__) do
      {module, opts} ->
        entries =
          case ActivityBinding.query_owner(state) do
            {:ok, {owner, _}} -> Activities.list(owner)
            _ -> []
          end

        history = Enum.reject(context.history, &(&1.id == event.id))
        module.interpret(event.input, history, entries, Keyword.put(opts, :agent, state.agent))

      nil ->
        :cont
    end
  end

  def interpret(_state, _event, _context), do: :cont

  @doc false
  def acquire({:reply, text}, ctx), do: Server.respond(ctx, text)
  def acquire({:start, type, args, opts}, ctx), do: Server.start_activity(ctx, type, args, opts)

  def acquire({:signal, ref, signal, opts}, ctx),
    do: Server.signal_activity(ctx, ref, signal, opts)

  def acquire({:restart, ref}, ctx), do: Server.restart_activity(ctx, ref)
  def acquire({:cancel, ref, opts}, ctx), do: Server.cancel_activity(ctx, ref, opts)
end
