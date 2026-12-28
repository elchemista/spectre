defmodule SpectreEffectExecutorContractTest.Executor do
  @moduledoc false

  @behaviour Spectre.Effect.Executor

  @impl true
  def execute(effect, ctx, opts) do
    if test_pid = Keyword.get(opts, :test_pid) do
      send(test_pid, {:effect_executor_called, effect.id, ctx, opts})
    end

    case effect.name do
      :ok -> {:ok, %{agent: ctx.agent, payload: effect.payload}}
      :raw -> :raw_result
      :error -> {:error, :declined}
      :large -> {:ok, String.duplicate("x", 128)}
      :raise -> raise "executor secret"
      :throw -> throw(:executor_throw)
      :exit -> exit(:executor_exit)
      :timeout -> Process.sleep(100)
    end
  end
end

defmodule SpectreEffectExecutorContractTest.Extension do
  @moduledoc false

  @behaviour Spectre.Extension

  @impl true
  def id, do: :effect_executor_contract

  @impl true
  def api_version, do: 1

  @impl true
  def compile(_owner, opts), do: {:ok, opts}

  @impl true
  def effect_executors(opts), do: Keyword.fetch!(opts, :executors)
end

defmodule SpectreEffectExecutorContractTest.EmptyExtension do
  @moduledoc false
  @behaviour Spectre.Extension
  @impl true
  def id, do: :empty_effect_executor_contract
end

defmodule SpectreEffectExecutorContractTest.InvalidExtension do
  @moduledoc false
  @behaviour Spectre.Extension
  @impl true
  def id, do: :invalid_effect_executor_contract
  @impl true
  def effect_executors(_opts), do: [:invalid]
end

defmodule SpectreEffectExecutorContractTest.Agent do
  @moduledoc false

  use Spectre.Agent

  alias Spectre.Effect.Executor.Mount

  Spectre.Extension.register!(
    __MODULE__,
    SpectreEffectExecutorContractTest.Extension,
    executors: [
      {:observation, SpectreEffectExecutorContractTest.Executor, extension_option: :mounted},
      {:raw_observation, SpectreEffectExecutorContractTest.Executor},
      Mount.new(
        :missing_executor,
        SpectreEffectExecutorContractTest.MissingExecutor
      )
    ]
  )
end

defmodule SpectreEffectExecutorContractTest.DuplicateExtension do
  @moduledoc false
  @behaviour Spectre.Extension
  @impl true
  def id, do: :duplicate_effect_executor_contract

  @impl true
  def effect_executors(_opts) do
    [
      {:duplicate_kind, SpectreEffectExecutorContractTest.Executor},
      {:duplicate_kind, SpectreEffectExecutorContractTest.Executor}
    ]
  end
end

defmodule SpectreEffectExecutorContractTest.DuplicateAgent do
  @moduledoc false
  use Spectre.Agent

  Spectre.Extension.register!(
    __MODULE__,
    SpectreEffectExecutorContractTest.DuplicateExtension
  )
end

defmodule SpectreEffectExecutorContractTest do
  use ExUnit.Case, async: true

  alias Spectre.Effect.Executor.Mount
  alias Spectre.EffectConfig
  alias Spectre.Extension
  alias Spectre.Extension.Mount, as: ExtensionMount

  @agent SpectreEffectExecutorContractTest.Agent
  @executor SpectreEffectExecutorContractTest.Executor

  test "extension executors normalize all supported mount forms" do
    assert [
             %Mount{kind: :observation, module: @executor, opts: [extension_option: :mounted]},
             %Mount{kind: :raw_observation, module: @executor, opts: []},
             %Mount{
               kind: :missing_executor,
               module: SpectreEffectExecutorContractTest.MissingExecutor,
               opts: []
             }
           ] = EffectConfig.executors(@agent)

    assert {:ok, %Mount{module: @executor}} = EffectConfig.executor(@agent, :observation)

    assert {:error, {:unsupported_effect_kind, :unknown}} =
             EffectConfig.executor(@agent, :unknown)

    empty = ExtensionMount.new(SpectreEffectExecutorContractTest.EmptyExtension, [])
    assert Extension.effect_executors(empty) == []

    invalid = ExtensionMount.new(SpectreEffectExecutorContractTest.InvalidExtension, [])

    assert_raise ArgumentError, ~r/invalid effect executor contribution/, fn ->
      Extension.effect_executors(invalid)
    end

    assert_raise ArgumentError, ~r/duplicate effect executor/, fn ->
      EffectConfig.executors(SpectreEffectExecutorContractTest.DuplicateAgent)
    end
  end

  test "executor mounts reject action ownership and malformed registrations" do
    assert %Mount{kind: :observation, module: @executor, opts: [mode: :read]} =
             Mount.new(:observation, @executor, mode: :read)

    assert_raise ArgumentError, ~r/options must be a keyword list/, fn ->
      Mount.new(:observation, @executor, [:not_keyword])
    end

    assert_raise ArgumentError, ~r/:action is reserved/, fn ->
      Mount.new(:action, @executor)
    end

    for invalid <- [
          {nil, @executor, []},
          {:observation, nil, []},
          {"observation", @executor, []},
          {:observation, @executor, %{}}
        ] do
      assert_raise ArgumentError, ~r/invalid effect executor/, fn ->
        invalid |> Tuple.to_list() |> then(&apply(Mount, :new, &1))
      end
    end
  end
end
