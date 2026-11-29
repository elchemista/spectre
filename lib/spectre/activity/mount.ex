defmodule Spectre.Activity.Mount do
  @moduledoc """
  Compile-time mount of a reusable `Spectre.Activity` inside an Agent.

  A mount assigns a local identifier and binds logical Activity action names to
  concrete actions owned by the outer Agent.
  """

  defstruct [:id, :module, :definition_id, :definition_version, bindings: %{}, opts: []]

  @type t :: %__MODULE__{
          id: term(),
          module: module(),
          definition_id: term(),
          definition_version: pos_integer(),
          bindings: map(),
          opts: keyword()
        }

  @doc """
  Builds and validates an Activity mount from a compiled definition.
  """
  @spec new(module(), Spectre.Definition.t(), keyword()) :: t()
  def new(module, %Spectre.Definition{kind: :activity_mount} = definition, opts)
      when is_atom(module) and is_list(opts) do
    case Keyword.fetch(opts, :governed) do
      :error ->
        :ok

      {:ok, operations} when is_list(operations) ->
        unless Enum.all?(operations, &(is_atom(&1) or is_binary(&1) or is_tuple(&1))),
          do: raise(ArgumentError, "Activity governed: expects host operation references")

      _ ->
        raise ArgumentError, "Activity governed: expects a list of host operation references"
    end

    id = Keyword.get(opts, :as, definition.id)
    bindings = opts |> Keyword.get(:bind, []) |> normalize_bindings()

    %__MODULE__{
      id: id,
      module: module,
      definition_id: definition.id,
      definition_version: definition.version,
      bindings: bindings,
      opts: Keyword.drop(opts, [:as, :bind])
    }
  end

  @doc """
  Returns the runtime scope represented by a mount.
  """
  @spec scope(t()) :: {:activity_mount, term()}
  def scope(%__MODULE__{id: id}), do: {:activity_mount, id}

  @spec normalize_bindings(keyword() | map()) :: map()
  defp normalize_bindings(bindings) when is_list(bindings), do: Map.new(bindings)
  defp normalize_bindings(bindings) when is_map(bindings), do: bindings

  defp normalize_bindings(bindings) do
    raise ArgumentError, "Activity bind: must be a keyword list or map, got: #{inspect(bindings)}"
  end
end
