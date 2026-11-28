defmodule SpectreOperationValueContractTest do
  use ExUnit.Case, async: true

  alias Spectre.Operation.Definition
  alias Spectre.Operation.Spec

  test "Definition keeps a closed, unique local and imported operation catalog" do
    local = Spec.new(id: :local, kind: :function, executor: {__MODULE__, :execute})

    definition =
      Definition.new(
        id: :closed_catalog,
        version: 1,
        kind: :work,
        operations: [local],
        imports: [:global],
        branches: %{approved: [:local, :global]},
        waits: [:event],
        triggers: [:event]
      )

    assert Definition.validate(definition) == :ok
    assert {:ok, ^local} = Definition.operation(definition, :local)

    assert {:error, {:operation_not_registered, :global}} =
             Definition.operation(definition, :global)

    assert_raise ArgumentError, ~r/invalid_loop_definition_imports/, fn ->
      Definition.new(
        id: :duplicates,
        version: 1,
        kind: :work,
        imports: [:global, :global]
      )
    end

    assert_raise ArgumentError, ~r/invalid_loop_definition_branches/, fn ->
      Definition.new(
        id: :open_branch,
        version: 1,
        kind: :work,
        imports: [:global],
        branches: %{unsafe: [:not_registered]}
      )
    end
  end

  def execute(value, _context), do: {:ok, value}
end
