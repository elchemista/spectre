defmodule SpectreExternalPolicyResolutionTest.Actions do
  @moduledoc false

  def transfer(args, _ctx), do: {:ok, {:transferred, args}}
  def delete(args, _ctx), do: {:ok, {:deleted, args}}
  def status(args, _ctx), do: {:ok, {:status, args}}
end

defmodule SpectreExternalPolicyResolutionTest.Renderer do
  @moduledoc false

  def render(:approval_requested, _input, _ctx), do: "approval requested"
  def render(:approval_pending, _input, _ctx), do: "approval already pending"
  def render(:chat, input, _ctx), do: "chat:#{input.text}"
end

defmodule SpectreExternalPolicyResolutionTest.JournalStore do
  @moduledoc false
  @behaviour Spectre.Journal.Store

  @impl Spectre.Journal.Store
  def append(record, opts) do
    if pid = Keyword.get(opts, :pid), do: send(pid, {:external_policy_journal, record})
    :ok
  end
end

defmodule SpectreExternalPolicyResolutionTest.Agent do
  @moduledoc false

  use Spectre.Agent

  router(via: [:regex], semantic_cache?: false, classification_log?: false)

  actions SpectreExternalPolicyResolutionTest.Actions do
    protect(:transfer, with: :admin_approval, resolver: :external)
    protect(:delete, with: :admin_approval, resolver: :external)
  end

  approval_pending_reply(
    :approval_pending,
    renderer: {SpectreExternalPolicyResolutionTest.Renderer, :render}
  )

  policy :admin_approval do
    accept(:approved, regex: ~r/^yes$/i)
    reject(:rejected, regex: ~r/^no$/i)
  end

  flow :external_policy do
    on :TRANSFER, regex: ~r/^transfer$/i do
      action(:transfer,
        args: %{amount: 42},
        reply: :approval_requested,
        renderer: {SpectreExternalPolicyResolutionTest.Renderer, :render}
      )
    end

    on :DELETE, regex: ~r/^delete$/i do
      action(:delete,
        args: %{resource: "record"},
        reply: :approval_requested,
        renderer: {SpectreExternalPolicyResolutionTest.Renderer, :render}
      )
    end

    on :STATUS, regex: ~r/^status$/i do
      action(:status, args: %{scope: :current})
    end

    on :CHAT, regex: ~r/\S/u do
      reply(:chat, renderer: {SpectreExternalPolicyResolutionTest.Renderer, :render})
    end
  end
end

defmodule SpectreExternalPolicyResolutionTest do
  use ExUnit.Case, async: false

  alias Spectre.Awaitable
  alias Spectre.Effect
  alias Spectre.Result
  alias Spectre.State
  alias Spectre.State.Codec
  @agent SpectreExternalPolicyResolutionTest.Agent

  test "the DSL carries only explicit external resolver metadata" do
    protections = Spectre.Definition.protections(@agent)

    assert Enum.all?(protections, &(&1.resolver == :external))
    assert Enum.map(protections, & &1.policy) == [:admin_approval, :admin_approval]
  end

  test "State v5 round-trips external resolvers and defaults old payloads to conversation" do
    state = external_policy_state()

    assert {:ok, encoded} = Codec.encode(state)
    assert [encoded_awaitable] = encoded["awaitables"]
    assert encoded_awaitable["resolver"] == "external"

    assert {:ok, %State{awaitables: [%Awaitable{resolver: :external}]}} =
             Codec.decode(encoded)

    old_v5 = put_in(encoded, ["awaitables"], [Map.delete(encoded_awaitable, "resolver")])

    assert {:ok, %State{awaitables: [%Awaitable{resolver: :conversation}]}} =
             Codec.decode(old_v5)

    assert {:ok, conversation_encoded} = Codec.encode(Codec.decode!(old_v5))

    refute conversation_encoded
           |> Map.fetch!("awaitables")
           |> hd()
           |> Map.has_key?("resolver")

    invalid = put_in(encoded, ["awaitables", Access.at(0), "resolver"], "unknown")
    assert {:error, {:invalid_enum, "resolver", "unknown"}} = Codec.decode(invalid)

    invalid_state =
      put_in(
        state,
        [Access.key!(:awaitables), Access.at(0), Access.key!(:resolver)],
        :unknown
      )

    assert {:error, {:invalid_awaitable_resolver, :unknown}} = Codec.encode(invalid_state)
  end

  test "lifecycle command compatibility preserves typed policy outcomes" do
    refute Result.visible_reply?(%Result{reply_text: nil})

    assert {:error, :pending_effect_not_found} =
             Spectre.Lifecycle.apply(%State{}, {:approve_effect, "missing"})

    assert {:error, :no_open_policy} =
             Spectre.Lifecycle.apply(
               %State{},
               {:resolve_policy, "missing", :accept, :approved}
             )

    state = external_policy_state()
    awaitable = State.open_policy_awaitable(state)

    assert {:ok, transition} =
             Spectre.Lifecycle.apply(state, {:resolve_policy, :accept, :approved})

    assert transition.awaitable.id == awaitable.id
    assert transition.awaitable.status == :accepted

    addressed_state = external_policy_state()
    addressed = State.open_policy_awaitable(addressed_state)

    assert {:ok, addressed_transition} =
             Spectre.Lifecycle.apply(
               addressed_state,
               {:resolve_policy, addressed.id, :reject, :rejected}
             )

    assert addressed_transition.awaitable.status == :rejected

    invalid_effect =
      %{Effect.stage_action(%{name: :transfer}, @agent, :agent) | status: :completed}

    assert {:error, {:invalid_effect_transition, _id, :completed, :staged}} =
             Spectre.Lifecycle.stage(%State{}, invalid_effect)
  end

  defp external_policy_state do
    effect = Effect.stage_action(%{name: :transfer}, @agent, :agent)

    {:ok, transition} =
      Spectre.Lifecycle.stage(
        %State{},
        effect,
        %{policy: :admin_approval, resolver: :external}
      )

    transition.to
  end
end
