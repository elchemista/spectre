defmodule SpectreRuntimeSafetyTest do
  use ExUnit.Case, async: false

  alias Spectre.Effect
  alias Spectre.Router.SemanticCache.Learned
  alias Spectre.Router.SemanticCache.Owner

  defmodule Actions do
    def succeed(args), do: {:ok, args}
    def return_error(_args), do: {:error, :denied}
    def explode(_args), do: raise("boom")

    def capture(_args, ctx) do
      send(
        Keyword.fetch!(ctx.opts, :test_pid),
        {:action_context, ctx.opts[:effect_id], ctx.opts[:idempotency_key]}
      )

      :captured
    end
  end

  defmodule OtherActions do
    def dangerous(_args), do: :dangerous
  end

  defmodule ActionAgent do
    use Spectre.Agent
    actions(SpectreRuntimeSafetyTest.Actions)
  end

  defmodule FailingStateStore do
    def load(_input, _agent, _opts), do: {:error, :store_unavailable}
  end

  defmodule RestoreAgent do
    use Spectre.Agent
    state(SpectreRuntimeSafetyTest.FailingStateStore)
  end

  defmodule IdleAgent do
    use Spectre.Agent
    idle(5)
  end

  defmodule RecordingStateStore do
    def load(_input, _agent, _opts), do: {:ok, %Spectre.State{}}

    def persist(state, _input, _agent, opts) do
      send(Keyword.fetch!(opts, :test_pid), {:state_persisted, state})
      :ok
    end
  end

  defmodule FailingMemoryStore do
    def remember(_payload, _opts), do: {:error, :memory_unavailable}
  end

  defmodule PersistenceAgent do
    use Spectre.Agent
    state(SpectreRuntimeSafetyTest.RecordingStateStore)
    memory(SpectreRuntimeSafetyTest.FailingMemoryStore)
  end

  test "effects and awaitables use durable UUIDv7 identities" do
    effect = Effect.stage(%{name: :succeed})
    awaitable = Spectre.Awaitable.open_policy(:confirm, effect)

    assert effect.id =~
             ~r/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/

    assert awaitable.id =~
             ~r/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/

    assert effect.idempotency_key == "effect:" <> effect.id
  end

  test "semantic cache tables belong to the supervised owner" do
    owner = Process.whereis(Owner)

    assert is_pid(owner)
    assert :ets.info(Learned, :owner) == owner
  end

  test "semantic vector collections have durable owners and discard duplicate builds" do
    assert {:ok, first} =
             Owner.new_collection(
               dimensions: 2,
               metric: :cosine,
               index: :flat
             )

    assert {:ok, duplicate} =
             Owner.new_collection(
               dimensions: 2,
               metric: :cosine,
               index: :flat
             )

    first_table = first.store_state.table
    duplicate_table = duplicate.store_state.table
    first_owner = first.store_state.owner
    duplicate_owner = duplicate.store_state.owner

    assert :ets.info(first_table, :owner) == first_owner
    assert :ets.info(duplicate_table, :owner) == duplicate_owner
    assert Process.alive?(first_owner)
    assert Process.alive?(duplicate_owner)

    key = {{:agent, __MODULE__}, :duplicate_build}
    first_index = %{collection: first, inserted_at: 1}
    duplicate_index = %{collection: duplicate, inserted_at: 2}

    assert {:ok, ^first_index} =
             Owner.cache_index(
               Learned,
               key,
               first_index,
               4
             )

    assert {:ok, ^first_index} =
             Owner.cache_index(
               Learned,
               key,
               duplicate_index,
               4
             )

    assert :undefined == :ets.info(duplicate_table)
    refute Process.alive?(duplicate_owner)
    assert Process.alive?(first_owner)
    assert :ok = Owner.clear_indexes(__MODULE__)
    assert :undefined == :ets.info(first_table)
    refute Process.alive?(first_owner)
  end
end
