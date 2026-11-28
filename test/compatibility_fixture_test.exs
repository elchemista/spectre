defmodule SpectreCompatibilityFixtureTest do
  use ExUnit.Case, async: true

  alias Spectre.Awaitable
  alias Spectre.Effect
  alias Spectre.State
  alias Spectre.State.Codec

  @fixtures Path.expand("fixtures/compatibility/0.1.6", __DIR__)

  @state_fixture_atoms [
    :baseline,
    :beam,
    :captured_at,
    :checkpoint,
    :confirm_publish,
    :created_at,
    :dsl,
    :event,
    :fixture,
    :local,
    :locale,
    :memory,
    :policy_opened,
    :prompt,
    :publish,
    :publishing,
    :run_id,
    :skill,
    :source,
    :telegram,
    :via,
    :waiting
  ]

  test "the permanent State v5 fixture restores its lifecycle ownership" do
    _loaded_atoms = @state_fixture_atoms
    fixture = File.read!(Path.join(@fixtures, "state-v5.json"))

    assert {:ok,
            %State{
              state_version: 5,
              revision: 12,
              conversation_id: {:beam, :telegram, "chat-42"},
              current_flow: :publishing,
              current_scope: {:skill, :baseline},
              data: %{
                checkpoint: :waiting,
                locale: "it",
                captured_at: ~U[2026-07-31 08:15:00Z]
              },
              memory_refs: [{:memory, "note-7"}]
            } = state} = Codec.decode(fixture)

    assert [
             %Effect{
               id: "effect-state-v5-001",
               name: :publish,
               owner: Spectre,
               scope: {:skill, :baseline},
               run_id: "run-compat-001",
               status: :waiting_policy,
               policy: :confirm_publish
             }
           ] = state.pending_effects

    assert [
             %Awaitable{
               id: "awaitable-state-v5-001",
               subject_id: "effect-state-v5-001",
               run_id: "run-compat-001",
               status: :open,
               attempts: 1
             }
           ] = state.awaitables

    assert [%{event: :policy_opened, run_id: "run-compat-001"}] = state.trace
  end
end
