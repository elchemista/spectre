defmodule Spectre.Flow.Navigation do
  @moduledoc """
  Conversational topics for a single Server. Declare a destination on a local
  Agent flow with `navigation: [description: "Prices", prompt: :pricing]`.
  Topics normally replace one another. A destination with `mode: :push`
  suspends the previous topic. Chat is the base of the stack.

  Entering a suspended topic resumes it. `:resume` accepts only suspended
  topics. `:leave` returns to the nearest suspended topic that is available
  for the current input and drops the levels above it.

  Read `ctx.navigation` in a Server callback and use `Spectre.Server.navigate/3`
  to request a transition. The runtime keeps the stack and dispatch provenance
  separate. Navigation never selects a handler or executes an action.
  """

  alias Spectre.Flow.Constraint
  alias Spectre.Rule

  @max_depth 8
  @max_id_bytes 255

  @type move :: :leave | {:enter | :resume, atom() | String.t()}
  @type choice :: %{id: String.t(), description: String.t()}
  @type t :: %{
          active: atom(),
          suspended: [atom()],
          prompt: atom(),
          choices: [choice()]
        }

  @doc "Returns just the model-facing IDs and descriptions for a callback view."
  @spec menu(t()) :: map()
  def menu(view) do
    %{
      active: Atom.to_string(view.active),
      suspended: Enum.map(view.suspended, &Atom.to_string/1),
      choices: view.choices
    }
  end

  @doc false
  def initial([]), do: nil
  def initial(_catalog), do: %{active: :chat, suspended: [], attempted: nil, preferred: nil}

  @doc false
  def validate_snapshot(nil, _catalog), do: :ok

  def validate_snapshot(
        %{active: active, suspended: stack, attempted: id, preferred: preferred} = value,
        [_ | _] = catalog
      )
      when map_size(value) == 4 and is_list(stack) and (is_nil(id) or is_binary(id)) do
    path = stack ++ [active]
    names = [:chat | Enum.map(catalog, & &1.name)]

    if length(stack) <= @max_depth and hd(path) == :chat and
         path == Enum.uniq(path) and Enum.all?(path, &(&1 in names)) and
         valid_preference?(preferred),
       do: :ok,
       else: {:error, :invalid_navigation_checkpoint}
  end

  def validate_snapshot(_, _), do: {:error, :invalid_navigation_checkpoint}

  # An ordinary route outside the topic catalog takes routing priority until
  # the next explicit selection. `nil` gives priority to the active topic.
  defp valid_preference?(nil), do: true

  defp valid_preference?({flow, scope}) when is_atom(flow) and not is_nil(flow),
    do: valid_scope?(scope)

  defp valid_preference?({[_ | _] = path, scope}) when is_list(path),
    do: valid_scope?(scope) and Enum.all?(path, &(is_atom(&1) and not is_nil(&1)))

  defp valid_preference?(_), do: false

  defp valid_scope?(scope), do: scope == :agent or match?({:activity_mount, _}, scope)

  @doc false
  def visible(catalog, nil), do: catalog

  def visible(catalog, input) do
    Enum.filter(catalog, fn entry ->
      Enum.any?(entry.conditions, fn {checks, constraints} ->
        Constraint.match?(constraints, input) and
          Rule.input_checks_match?(checks, input)
      end)
    end)
  end

  @doc false
  def view(state, visible) do
    current = Enum.find(visible, &(&1.name == state.active))
    active = if current, do: current.name, else: :chat
    names = [:chat | Enum.map(visible, & &1.name)]

    %{
      active: active,
      prompt: if(current, do: current.prompt, else: :chat),
      suspended: Enum.filter(state.suspended, &(&1 != active and &1 in names)),
      choices:
        for(
          entry <- visible,
          not overflow?(state, entry),
          do: Map.take(entry, [:id, :description])
        )
    }
  end

  defp overflow?(state, entry) do
    length(state.suspended) >= @max_depth and entry.name != state.active and
      entry.name not in state.suspended and entry.mode == :push
  end

  @doc false
  def normalize(:leave), do: :leave

  def normalize({op, name})
      when op in [:enter, :resume] and is_atom(name) and name not in [nil, true, false],
      do: normalize({op, Atom.to_string(name)})

  def normalize({op, id})
      when op in [:enter, :resume] and is_binary(id) and byte_size(id) in 1..@max_id_bytes do
    if String.valid?(id), do: {op, id}, else: :invalid
  end

  def normalize(_), do: :invalid

  @doc false
  def transition(%{suspended: []}, :leave, _visible), do: {:error, :empty_flow_stack}

  # Skip topics hidden from this input. The menu does not show them either.
  def transition(state, :leave, visible) do
    names = [:chat | Enum.map(visible, & &1.name)]
    resume(state, state.suspended |> Enum.reverse() |> Enum.find(:chat, &(&1 in names)))
  end

  def transition(state, {:resume, "chat"}, _visible), do: resume(state, :chat)

  def transition(state, {op, id}, visible) when op in [:enter, :resume] do
    case Enum.find(visible, &(&1.id == id)) do
      nil -> {:error, :unavailable_flow}
      entry when op == :resume -> resume(state, entry.name)
      entry -> enter(state, entry)
    end
  end

  def transition(_, _, _), do: {:error, :invalid_navigation}

  # A matched route has already selected its handler. Keep its topic in sync
  # even at capacity, retaining chat and the most recent return destinations.
  @doc false
  def routed(state, id, visible) do
    case transition(state, {:enter, id}, visible) do
      {:error, :flow_stack_full} ->
        [:chat, _oldest | recent] = state.suspended
        transition(%{state | suspended: [:chat | recent]}, {:enter, id}, visible)

      result ->
        result
    end
  end

  defp resume(state, name) do
    case Enum.split_while(state.suspended, &(&1 != name)) do
      {_, []} -> {:error, :flow_not_suspended}
      {remaining, _} -> {:ok, %{state | active: name, suspended: remaining, preferred: nil}}
    end
  end

  defp enter(%{active: name} = state, %{name: name}), do: {:ok, %{state | preferred: nil}}

  defp enter(state, entry) do
    push? = state.active == :chat or entry.mode == :push

    cond do
      entry.name in state.suspended ->
        resume(state, entry.name)

      overflow?(state, entry) ->
        {:error, :flow_stack_full}

      true ->
        stack = if push?, do: state.suspended ++ [state.active], else: state.suspended
        {:ok, %{state | active: entry.name, suspended: stack, preferred: nil}}
    end
  end
end
