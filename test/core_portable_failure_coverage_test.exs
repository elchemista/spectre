defmodule SpectreCorePortableFailureCoverageTest.Agent do
  @moduledoc false
  use Spectre.Agent, id: :core_portable_failure_coverage_agent
end

defmodule SpectreCorePortableFailureCoverageTest do
  use ExUnit.Case, async: true

  alias Spectre.Awaitable
  alias Spectre.Definition
  alias Spectre.Definition.Canonical
  alias Spectre.Effect
  alias Spectre.Input
  alias Spectre.State
  alias Spectre.State.Codec, as: StateCodec
  alias SpectreCorePortableFailureCoverageTest.Agent

  test "canonical Definition lowering rejects malformed compiled sources and components" do
    definition = %Definition{id: :coverage_definition, owner: __MODULE__}

    assert {:ok, _canonical} = Canonical.lower(definition)

    for {source, shape} <- [
          {[], :list},
          {%{}, :map},
          {{:bad}, :tuple},
          {nil, :atom},
          {self(), :other}
        ] do
      assert {:error, {:invalid_compiled_definition_source, ^shape}} = Canonical.lower(source)
    end

    assert {:error, {:recursive_compiled_definition, Agent}} =
             Canonical.lower(Agent, ancestors: [Agent])

    assert {:error, {:invalid_definition_description, :bad}} =
             definition |> Map.put(:config, description: :bad) |> Canonical.lower()

    assert {:error, {:invalid_compiled_activity_mount_applicability, _reason}} =
             definition
             |> Map.merge(%{kind: :activity_mount, config: [applicability: :bad]})
             |> Canonical.lower()

    assert {:error, {:invalid_compiled_activity_mount_prompt_budget, _reason}} =
             definition
             |> Map.merge(%{kind: :activity_mount, config: [prompt_budget: -1]})
             |> Canonical.lower()

    assert {:error, {:invalid_compiled_activity_mount, 0, :atom}} =
             definition |> Map.put(:activity_mounts, [:bad]) |> Canonical.lower()

    assert {:error, {:unknown_must_understand_component, "spectre.definition.change-surface/1"}} =
             definition
             |> Map.put(:change_surface, %{})
             |> Canonical.lower()

    assert {:error,
            {:nonportable_compiled_definition_value, [:handler, 0, :rules, :routing], :pid}} =
             definition
             |> Map.put(:rules, [%{label: :bad, handler: self()}])
             |> Canonical.lower()
  end

  test "State transport rejects malformed lifecycle members before persistence" do
    assert {:error, {:invalid_effect, :atom}} =
             StateCodec.encode(%State{pending_effects: [:invalid]})

    assert {:error, {:invalid_awaitable, :atom}} =
             StateCodec.encode(%State{awaitables: [:invalid]})

    assert {:error, :improper_state_list} =
             StateCodec.encode(%State{data: %{invalid: [1 | 2]}})

    effect = Effect.stage_action(%{name: :publish}, __MODULE__, :agent)
    awaitable = Awaitable.open_policy(:confirm, effect)

    assert {:error, {:invalid_lifecycle_run_id, :effect, ""}} =
             StateCodec.encode(%State{pending_effects: [%{effect | run_id: ""}]})

    assert {:error, {:invalid_lifecycle_run_id, :awaitable, ""}} =
             StateCodec.encode(%State{awaitables: [%{awaitable | run_id: ""}]})
  end

  test "State compatibility helpers preserve ownership and fail closed on stale effects" do
    first = Effect.stage_action(%{name: :first}, __MODULE__, :agent)
    second = Effect.stage_action(%{name: :second}, __MODULE__, :agent)
    awaitable = Awaitable.open_policy(:confirm, first)

    state = %State{
      pending_effects: [first, second],
      planned_effects: [first, second],
      awaitables: [awaitable, %{awaitable | id: "other", subject_id: second.id}]
    }

    claimed = State.claim_run_lifecycle(state, "run:coverage")
    assert Enum.map(claimed.pending_effects, & &1.run_id) == ["run:coverage", nil]
    assert Enum.map(claimed.planned_effects, & &1.run_id) == ["run:coverage", nil]
    assert Enum.map(claimed.awaitables, & &1.run_id) == ["run:coverage", nil]

    cancelled = State.cancel_pending(claimed, "run:coverage")
    refute Enum.any?(cancelled.pending_effects, &(&1.run_id == "run:coverage"))

    completed = %{first | status: :completed}
    stale = %State{pending_effects: [completed], planned_effects: [completed]}
    assert {^stale, nil} = State.complete_pending_effect(stale, :duplicate)

    assert %State{awaitables: [^awaitable]} =
             State.new(%{pending_effects: [], awaitables: [awaitable]})

    assert %State{} = State.new(%Input{text: "foreign struct"})
  end
end
