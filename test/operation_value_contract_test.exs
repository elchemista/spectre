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

  alias Spectre.Operation.{Budget, Retry, Validator}

  defmodule Checks do
    def validate(:ok), do: :ok
    def validate(true), do: true
    def validate(:normalized), do: {:ok, :normalized}
    def validate(false), do: false
    def validate(:error), do: {:error, :invalid}
    def validate(:invalid_reply), do: {:unexpected, :reply}
    def validate(:raise), do: raise("validator failed")
    def validate(:throw), do: throw(:validator_failed)

    def accept(value) when is_integer(value), do: :ok
    def accept(_value), do: {:error, :not_integer}
  end

  test "custom validators contain failures and primitive validators reject wrong input shapes" do
    Enum.each(
      [
        {nil, self()},
        {:any, self()},
        {:map, %{}},
        {:list, []},
        {:binary, "value"},
        {:integer, 1},
        {:number, 1.5},
        {:atom, :value},
        {:boolean, true}
      ],
      fn {validator, value} -> assert :ok = Validator.validate(validator, value, :field) end
    )

    assert {:error, {:invalid_operation_value, :field, :map, :list}} =
             Validator.validate(:map, [], :field)

    assert :ok = Validator.validate(Checks, :ok, :field)
    assert :ok = Validator.validate({Checks, :accept}, 1, :field)
    assert :ok = Validator.validate(Checks, true, :field)
    assert :ok = Validator.validate(Checks, :normalized, :field)

    assert {:error, {:operation_validation_failed, :field}} =
             Validator.validate(Checks, false, :field)

    assert {:error, {:operation_validation_failed, :field, :invalid}} =
             Validator.validate(Checks, :error, :field)

    assert {:error, {:invalid_operation_validation_reply, :field, {:tuple, 2}}} =
             Validator.validate(Checks, :invalid_reply, :field)

    assert {:error, {:operation_validator_exception, :field, Checks, :validate, RuntimeError}} =
             Validator.validate(Checks, :raise, :field)

    assert {:error,
            {:operation_validator_failure, :field, Checks, :validate, :throw, :validator_failed}} =
             Validator.validate(Checks, :throw, :field)

    assert {:error, {:operation_validator_missing, :field, Checks, :missing}} =
             Validator.validate({Checks, :missing}, :ok, :field)

    assert {:error, {:operation_validator_not_loaded, :field, _module}} =
             Validator.validate(
               {__MODULE__.MissingValidator, :validate},
               :ok,
               :field
             )

    assert {:error, {:invalid_operation_validator, :field, []}} =
             Validator.validate([], :ok, :field)

    assert :ok = Validator.domain(nil, :anything, :domain)
    assert :ok = Validator.domain([:a, :b], :b, :domain)

    assert {:error, {:operation_value_outside_domain, :domain, :c}} =
             Validator.domain([:a, :b], :c, :domain)

    for {value, shape} <- [
          {:secret, :atom},
          {"secret", :binary},
          {3, :integer},
          {0.2, :number},
          {%{}, :map},
          {self(), :other}
        ] do
      assert {:error, {:invalid_operation_value, :field, :list, ^shape}} =
               Validator.validate(:list, value, :field)
    end
  end

  test "retry delays respect the attempt cap and requested failure classes" do
    constant = Retry.new(max_attempts: 3, strategy: :constant, base_delay_ms: 5, max_delay_ms: 20)
    linear = Retry.new(max_attempts: 4, strategy: :linear, base_delay_ms: 5, max_delay_ms: 20)
    exponential = Retry.new(max_attempts: 5, base_delay_ms: 5, max_delay_ms: 20)
    assert Retry.delay(constant, 3) == 5
    assert Retry.delay(linear, 3) == 15
    assert Retry.delay(exponential, 4) == 20
    assert Retry.retry?(constant, :error, 2)
    refute Retry.retry?(constant, :error, 3)
    refute Retry.retry?(constant, :other, 1)

    assert_raise ArgumentError, fn -> Retry.new(max_attempts: 0) end
    assert_raise ArgumentError, fn -> Retry.new(strategy: :unknown) end
    assert_raise ArgumentError, fn -> Retry.new(base_delay_ms: 10, max_delay_ms: 1) end
    assert_raise ArgumentError, fn -> Retry.new(retry_on: ["error"]) end
  end

  test "budget consumption is bounded across dimensions and validates restored data" do
    budget =
      Budget.new(
        [steps: 2, attempts: 3, retries: 1, duration_ms: 100, pages: 2, cost: 5],
        1_000
      )

    assert :ok = Budget.validate(budget)
    assert Budget.remaining(budget, :steps) == 2
    assert Budget.remaining(Budget.new(nil, 1_000), :steps) == :infinity

    consumed = Budget.consume(budget, steps: 2, attempts: 1, pages: 1, cost: 2.5)
    assert Budget.exhausted(consumed, 1_050) == {:steps, 2, 2}
    assert Budget.remaining(consumed, :pages) == 1
    assert Budget.remaining(consumed, :cost) == 2.5

    legacy = %{
      budget
      | limits: Map.delete(budget.limits, :pages),
        consumed: Map.delete(budget.consumed, :pages)
    }

    upgraded = Budget.new(legacy, 1_000)
    assert upgraded.limits.pages == nil
    assert upgraded.consumed.pages == 0
    assert Budget.remaining(upgraded, :pages) == :infinity

    duration_only = Budget.new([duration_ms: 10], 1_000)
    assert Budget.exhausted(duration_only, 1_010) == {:duration_ms, 10, 10}
    assert_raise ArgumentError, fn -> Budget.consume(budget, unknown: 1) end
    assert_raise ArgumentError, fn -> Budget.consume(budget, pages: 0.5) end
    assert_raise ArgumentError, fn -> Budget.new([pages: 0.5], 1_000) end

    invalid_budget = [
      {%{budget | limits: []}, :invalid_operational_budget_limits},
      {%{budget | limits: %{steps: 1}}, :invalid_operational_budget_dimensions},
      {%{budget | limits: Map.put(budget.limits, :steps, -1)},
       {:invalid_operational_budget_limit, {:steps, -1}}},
      {%{budget | limits: Map.put(budget.limits, :pages, 0.5)},
       {:invalid_operational_budget_limit, {:pages, 0.5}}},
      {%{budget | consumed: []}, :invalid_operational_budget_consumption},
      {%{budget | started_at: -1}, :invalid_operational_budget_start},
      {%{budget | deadline_at: 999}, :invalid_operational_budget_deadline},
      {%{budget | resources: []}, :invalid_operational_budget_resources}
    ]

    Enum.each(invalid_budget, fn {value, reason} ->
      assert {:error, ^reason} = Budget.validate(value)
    end)

    assert Budget.remaining(budget, :duration_ms) == 0
    assert Budget.remaining(Budget.new(nil, 1_000), :duration_ms) == :infinity
  end

  def execute(value, _context), do: {:ok, value}
end
