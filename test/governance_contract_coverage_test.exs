defmodule SpectreGovernanceContractCoverageTest.PredicateCallbacks do
  @moduledoc false

  def execute(_payload, _context), do: true
  def arity_one(_payload), do: {:ok, true}
  def declared_error(_payload), do: {:error, :predicate_rejected}
end

defmodule SpectreGovernanceContractCoverageTest.MissingPredicateCallback do
  @moduledoc false
end

defmodule SpectreGovernanceContractCoverageTest.PredicateRegistry do
  @moduledoc false

  alias Spectre.Operation.Spec
  alias SpectreGovernanceContractCoverageTest.MissingPredicateCallback
  alias SpectreGovernanceContractCoverageTest.PredicateCallbacks

  def __spectre_config__ do
    [
      operations: [
        predicate(:default_callback, PredicateCallbacks),
        predicate(:arity_one, {PredicateCallbacks, :arity_one}),
        predicate(:declared_error, {PredicateCallbacks, :declared_error}),
        predicate(:missing_callback, {MissingPredicateCallback, :evaluate}),
        predicate(:unloaded_callback, {unloaded_callback(), :evaluate}),
        predicate("string_predicate", {PredicateCallbacks, :arity_one})
      ]
    ]
  end

  defp predicate(id, executor) do
    Spec.new(
      id: id,
      executor: executor,
      input: :map,
      output: :boolean,
      side_effect: :none
    )
  end

  defp unloaded_callback,
    do: SpectreGovernanceContractCoverageTest.UnloadedPredicateCallback
end

defmodule SpectreGovernanceContractCoverageTest.Agent do
  @moduledoc false

  use Spectre.Agent, id: :governance_contract_coverage_agent
end

defmodule SpectreGovernanceContractCoverageTest do
  use ExUnit.Case, async: true

  alias Spectre.Input
  alias Spectre.Prompt.Predicate
  alias SpectreGovernanceContractCoverageTest.PredicateRegistry

  test "prompt predicates preserve the closed callback and reply contract" do
    input = Input.new("inspect")

    assert {:ok, true, %{"matched" => true, "predicate_ref" => "default_callback"}} =
             Predicate.evaluate(
               %{predicate_ref: "default_callback"},
               input,
               %{request_id: "request-1"},
               agent: PredicateRegistry
             )

    assert {:ok, true, %{"matched" => true, "predicate_ref" => "arity_one"}} =
             evaluate_predicate("arity_one", input)

    assert {:ok, true, %{"matched" => true, "predicate_ref" => "string_predicate"}} =
             evaluate_predicate("string_predicate", input)

    assert {:error, :predicate_rejected} = evaluate_predicate("declared_error", input)

    assert {:error, {:prompt_predicate_callback_missing, :missing_callback}} =
             evaluate_predicate("missing_callback", input)

    assert {:error, {:prompt_predicate_not_loaded, :unloaded_callback}} =
             evaluate_predicate("unloaded_callback", input)
  end

  defp evaluate_predicate(ref, input) do
    Predicate.evaluate(
      %{"predicate_ref" => ref},
      input,
      %{},
      agent: PredicateRegistry
    )
  end
end
