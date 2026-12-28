defmodule Spectre.Flow.Navigation do
  @moduledoc """
  Conversational topics for a single Server. Declare a destination on a local
  Agent flow with `navigation: [description: "Prices", prompt: :pricing]`.
  Topics normally replace one another. A destination with `mode: :push`
  suspends the previous topic. Chat is the base of the stack.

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
  def initial(_catalog), do: %{active: :chat, suspended: [], attempted: nil}

  @doc false
  def validate_snapshot(nil, _catalog), do: :ok

  def validate_snapshot(
        %{active: active, suspended: stack, attempted: id} = value,
        [_ | _] = catalog
      )
      when map_size(value) == 3 and is_list(stack) and (is_nil(id) or is_binary(id)) do
    path = stack ++ [active]
    names = [:chat | Enum.map(catalog, & &1.name)]

    if length(stack) <= @max_depth and hd(path) == :chat and
         path == Enum.uniq(path) and Enum.all?(path, &(&1 in names)),
       do: :ok,
       else: {:error, :invalid_navigation_checkpoint}
  end

  def validate_snapshot(_, _), do: {:error, :invalid_navigation_checkpoint}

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
    names = [:chat | Enum.map(visible, & &1.name)]

    %{
      active: if(current, do: current.name, else: :chat),
      prompt: if(current, do: current.prompt, else: :chat),
      suspended: if(current, do: Enum.filter(state.suspended, &(&1 in names)), else: []),
      choices: Enum.map(visible, &Map.take(&1, [:id, :description]))
    }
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

  def transition(state, :leave, visible),
    do: transition(state, {:resume, Atom.to_string(List.last(state.suspended))}, visible)

  def transition(state, {:resume, "chat"}, _visible), do: resume(state, :chat)

  def transition(state, {op, id}, visible) when op in [:enter, :resume] do
    case Enum.find(visible, &(&1.id == id)) do
      nil -> {:error, :unavailable_flow}
      entry when op == :resume -> resume(state, entry.name)
      entry -> enter(state, entry)
    end
  end

  def transition(_, _, _), do: {:error, :invalid_navigation}

  defp resume(state, name) do
    case Enum.split_while(state.suspended, &(&1 != name)) do
      {_, []} -> {:error, :flow_not_suspended}
      {remaining, _} -> {:ok, %{state | active: name, suspended: remaining}}
    end
  end

  defp enter(%{active: name} = state, %{name: name}), do: {:ok, state}

  defp enter(state, entry) do
    push? = state.active == :chat or entry.mode == :push

    cond do
      entry.name in state.suspended ->
        {:error, :flow_already_suspended}

      push? and length(state.suspended) >= @max_depth ->
        {:error, :flow_stack_full}

      true ->
        stack = if push?, do: state.suspended ++ [state.active], else: state.suspended
        {:ok, %{state | active: entry.name, suspended: stack}}
    end
  end
end
