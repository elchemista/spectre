defmodule Spectre.Server.Runtime.Navigation do
  @moduledoc false

  alias Spectre.Flow.{Navigation, Port}
  alias Spectre.Flow.Navigation.Decoder
  alias Spectre.Server.Runtime.{Results, Turn}

  def catalog(agent) do
    if function_exported?(agent, :__spectre_config__, 0),
      do: Keyword.get(agent.__spectre_config__(), :flow_navigation, []),
      else: []
  end

  def view(%{navigation: topic} = state, event) when not is_nil(topic),
    do: Navigation.view(topic, visible(state, event))

  def view(_, _), do: nil

  defp visible(state, event),
    do: Navigation.visible(catalog(state.agent), if(event, do: event.input))

  # Older checkpoints have no topic. Keep their last route as the preference.
  def restored(%{navigation: %{} = saved}, _initial), do: saved

  def restored(%{current_flow: flow, current_scope: scope}, %{} = initial)
      when not is_nil(flow),
      do: %{initial | preferred: {flow, scope}}

  def restored(_, initial), do: initial

  # A route can change the topic. A topic request cannot manufacture a route.
  # Interrupts leave both the topic and the routing preference untouched.
  def selected(
        %{navigation: %{} = topic} = state,
        %{flow: name, scope: scope, rule: %{global?: false}} = route,
        event
      )
      when is_atom(name) and not is_nil(name) do
    case routed_topic(state, topic, route, event) do
      {:ok, next} -> %{state | navigation: next}
      _ -> %{state | navigation: %{topic | preferred: {name, scope}}}
    end
  end

  def selected(state, _, _), do: state

  defp routed_topic(
         state,
         topic,
         %{flow: name, scope: :agent, rule: %{flow_path: [name]}} = route,
         event
       )
       when name != :chat do
    if is_nil(Port.owner(route)),
      do: Navigation.transition(topic, {:enter, Atom.to_string(name)}, visible(state, event))
  end

  defp routed_topic(_, _, _, _), do: nil

  # The last explicit selection wins, whether it was a route or a move.
  def preference(%{navigation: %{preferred: {flow, scope}}}, _event), do: {flow, scope}

  def preference(%{navigation: %{active: :chat}}, _event), do: {nil, nil}

  def preference(%{navigation: %{active: name}} = state, event) do
    if Enum.any?(visible(state, event), &(&1.name == name)), do: {name, :agent}, else: {nil, nil}
  end

  def preference(state, _event), do: {state.current_flow, state.current_scope}

  def execute(state, move, opts, event) do
    worker = %{
      kind: :navigate,
      tag: Keyword.get(opts, :on_result, :navigate),
      command_id: state.active_command,
      event: event,
      opts: opts
    }

    {state, result} = apply_move(state, move, event)
    # Stage the new topic and the result in one inbox checkpoint. Recovery
    # dispatches this saved result, never a second push for the same command.
    Results.receive_result(state, worker, result)
  end

  defp apply_move(%{navigation: nil} = state, _, _), do: {state, {:error, :navigation_disabled}}

  defp apply_move(%{current: %{id: id}, navigation: topic} = state, move, %{id: id} = event) do
    cond do
      topic.attempted == id ->
        {state, {:error, :navigation_limit}}

      state.foreground != nil ->
        {state, {:error, :pending_in_foreground}}

      true ->
        topic = %{topic | attempted: id}

        case Navigation.transition(topic, move, visible(state, event)) do
          {:ok, next} -> {%{state | navigation: next}, {:navigated, next.active}}
          {:error, _} = error -> {%{state | navigation: topic}, error}
        end
    end
  end

  defp apply_move(state, _, _), do: {state, {:error, :stale_navigation}}

  def generate(%{navigation: nil}, _, _, _, _), do: {:error, :navigation_disabled}

  def generate(_state, nil, _, _, _), do: {:error, :stale_navigation}

  def generate(state, event, request, decoder, invoke) do
    limited? = state.navigation.attempted == Turn.event_id(event)
    menu = state |> view(event) |> Navigation.menu()
    menu = if limited?, do: %{menu | choices: [], suspended: []}, else: menu
    request = %{request | assigns: Map.put(request.assigns, :navigation, menu), preview: :off}
    Decoder.interpret(invoke.(request), decoder, limited?)
  end
end
