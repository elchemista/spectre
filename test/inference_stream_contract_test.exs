defmodule SpectreInferenceStreamContractTest.Model do
  @moduledoc false

  @behaviour Spectre.LLM

  @impl Spectre.LLM
  def complete(_prompt, _opts), do: {:error, :streaming_must_not_call_complete}
end

defmodule SpectreInferenceStreamContractTest.DropTokenSanitizer do
  @moduledoc false

  @behaviour Spectre.Reply.Sanitizer

  @impl true
  def sanitize(text, opts), do: String.replace(text, Keyword.fetch!(opts, :token), "")

  @impl true
  def init_stream(opts), do: {:ok, Keyword.fetch!(opts, :token)}

  @impl true
  def sanitize_chunk(text, token), do: {:ok, String.replace(text, token, ""), token}

  @impl true
  def finish_stream(_token), do: {:ok, ""}
end

defmodule SpectreInferenceStreamContractTest.TerminalOnlySanitizer do
  @moduledoc false

  @behaviour Spectre.Reply.Sanitizer

  @impl true
  def sanitize(text, _opts), do: text
end

defmodule SpectreInferenceStreamContractTest.PullAdapter do
  @moduledoc false

  @behaviour Spectre.Inference.StreamAdapter

  @impl Spectre.Inference.StreamAdapter
  def capabilities(_profile, opts) do
    base = [:stream, :pull_transport]
    MapSet.new(base ++ Keyword.get(opts, :capabilities, [:incremental_usage]))
  end

  @impl Spectre.Inference.StreamAdapter
  def open(descriptor, opts) do
    test_pid = Keyword.fetch!(opts, :test_pid)
    ref = make_ref()
    batches = select_batches(descriptor, opts)
    send(test_pid, {:stream_adapter, :opened, self()})

    {:ok,
     %{
       batches: batches,
       cancel_reply: Keyword.get(opts, :cancel_reply, :ok),
       ref: ref,
       test_pid: test_pid
     }, %{transport: :fixture}}
  end

  @impl Spectre.Inference.StreamAdapter
  def request_transport_item(%{batches: [:stall | rest]} = state) do
    send(state.test_pid, {:stream_adapter, :credit, self()})
    {:ok, %{state | batches: rest}}
  end

  def request_transport_item(%{batches: [events | rest]} = state) do
    send(state.test_pid, {:stream_adapter, :credit, self()})
    send(self(), {:stream_fixture, state.ref, events})
    {:ok, %{state | batches: rest}}
  end

  def request_transport_item(%{batches: []} = state) do
    send(state.test_pid, {:stream_adapter, :unexpected_credit, self()})
    {:error, :fixture_exhausted_without_terminal}
  end

  @impl Spectre.Inference.StreamAdapter
  def conformance_fixture(kind, oversized, _descriptor, opts)
      when kind in [:transport_chunk, :parser_residual] do
    bounds = Keyword.fetch!(opts, :spectre_bounds)
    {:ok, {:conformance_bound, kind, oversized}, %{spectre_bounds: bounds}}
  end

  @impl Spectre.Inference.StreamAdapter
  def handle_transport(
        {:conformance_bound, kind, payload},
        %{spectre_bounds: bounds} = state
      ) do
    limit = Keyword.fetch!(bounds, bound_key(kind))

    if byte_size(payload) > limit,
      do: {:error, :provider_stream_overflow, state},
      else: {:ok, [], state}
  end

  def handle_transport({:conformance, events}, state), do: {:ok, events, state}

  def handle_transport({:stream_fixture, ref, events}, %{ref: ref} = state),
    do: {:ok, events, state}

  def handle_transport(_message, state), do: {:ignore, state}

  @impl Spectre.Inference.StreamAdapter
  def cancel(state, reason) do
    send(state.test_pid, {:stream_adapter, :cancelled, reason})
    state.cancel_reply
  end

  defp bound_key(:transport_chunk), do: :max_transport_chunk_bytes
  defp bound_key(:parser_residual), do: :max_parser_residual_bytes

  defp select_batches(descriptor, opts) do
    case Keyword.get(opts, :steering_batches) do
      {marker, batches} when is_binary(marker) ->
        if String.contains?(descriptor.plan.rendered, marker),
          do: batches,
          else: Keyword.fetch!(opts, :batches)

      _none ->
        Keyword.fetch!(opts, :batches)
    end
  end
end

defmodule SpectreInferenceStreamContractTest.UnboundedPushAdapter do
  @moduledoc false

  @behaviour Spectre.Inference.StreamAdapter

  @impl Spectre.Inference.StreamAdapter
  def capabilities(_profile, _opts), do: MapSet.new([:stream, :push_transport])

  @impl Spectre.Inference.StreamAdapter
  def open(_descriptor, _opts), do: {:ok, %{}, %{}}

  @impl Spectre.Inference.StreamAdapter
  def handle_transport(_message, state), do: {:ignore, state}

  @impl Spectre.Inference.StreamAdapter
  def cancel(_state, _reason), do: :ok
end

defmodule SpectreInferenceStreamContractTest.BoundedPushAdapter do
  @moduledoc false

  @behaviour Spectre.Inference.StreamAdapter

  @impl Spectre.Inference.StreamAdapter
  def capabilities(_profile, _opts) do
    MapSet.new([:stream, :push_transport, :bounded_push_transport])
  end

  @impl Spectre.Inference.StreamAdapter
  def open(_descriptor, opts) do
    test_pid = Keyword.fetch!(opts, :test_pid)
    ref = make_ref()

    Enum.each(Keyword.fetch!(opts, :messages), fn events ->
      send(self(), {:bounded_push_fixture, ref, events})
    end)

    send(test_pid, {:push_adapter, :opened, self()})
    {:ok, %{ref: ref, test_pid: test_pid}, %{transport: :bounded_push_fixture}}
  end

  @impl Spectre.Inference.StreamAdapter
  def handle_transport({:bounded_push_fixture, ref, events}, %{ref: ref} = state),
    do: {:ok, events, state}

  def handle_transport(_message, state), do: {:ignore, state}

  @impl Spectre.Inference.StreamAdapter
  def cancel(state, reason) do
    send(state.test_pid, {:push_adapter, :cancelled, reason})
    :ok
  end
end

defmodule SpectreInferenceStreamContractTest.MissingStreamCapabilityAdapter do
  @moduledoc false

  @behaviour Spectre.Inference.StreamAdapter

  @impl Spectre.Inference.StreamAdapter
  def capabilities(_profile, _opts), do: MapSet.new([:pull_transport])

  @impl Spectre.Inference.StreamAdapter
  def open(_descriptor, _opts), do: {:ok, %{}, %{}}

  @impl Spectre.Inference.StreamAdapter
  def request_transport_item(state), do: {:ok, state}

  @impl Spectre.Inference.StreamAdapter
  def handle_transport(_message, state), do: {:ignore, state}

  @impl Spectre.Inference.StreamAdapter
  def cancel(_state, _reason), do: :ok
end

defmodule SpectreInferenceStreamContractTest.FenceSession do
  @moduledoc false

  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl GenServer
  def init(opts) do
    registry = Keyword.fetch!(opts, :registry)
    key = Keyword.fetch!(opts, :key)
    {:ok, _owner} = Registry.register(registry, key, %{})
    {:ok, Keyword.fetch!(opts, :event)}
  end

  @impl GenServer
  def handle_call({:next, _token, _consumer, _claim, _demand}, _from, event),
    do: {:reply, {:ok, [event]}, event}
end

defmodule SpectreInferenceStreamContractTest.Agent do
  @moduledoc false

  use Spectre.Agent, prompt_root: "test/fixtures/strategy_matrix/prompts"

  router(via: [:regex], semantic_cache?: false, classification_log?: false)

  flow :streaming do
    on :STREAM, regex: ~r/stream/i do
      ask(:base)
    end
  end
end

defmodule SpectreInferenceStreamContractTest.NonIncrementalPlanner do
  @moduledoc false

  @behaviour Spectre.Action.Planner

  @impl Spectre.Action.Planner
  def plan_response(text, _context, _opts), do: {:ok, %{reply_text: text, actions: []}}

  @impl Spectre.Action.Planner
  def clean_reply(text, _context, _opts), do: String.trim(text)
end

defmodule SpectreInferenceStreamContractTest.PlannerAgent do
  @moduledoc false

  use Spectre.Agent, prompt_root: "test/fixtures/strategy_matrix/prompts"

  action_planner(SpectreInferenceStreamContractTest.NonIncrementalPlanner)
  router(via: [:regex], semantic_cache?: false, classification_log?: false)

  flow :streaming do
    on :STREAM, regex: ~r/stream/i do
      ask(:base)
    end
  end
end

defmodule SpectreInferenceStreamContractTest do
  use ExUnit.Case, async: false

  alias Spectre.Inference.ProviderEvent
  alias Spectre.Inference.StreamAdapter
  alias Spectre.Inference.StreamAdapter.Conformance
  @adapter SpectreInferenceStreamContractTest.PullAdapter
  test "stream adapters fail closed when push transport has no upstream bound" do
    assert {:error, {:streaming_unsupported, :unbounded_push_transport}} =
             StreamAdapter.validate(
               SpectreInferenceStreamContractTest.UnboundedPushAdapter,
               :default
             )
  end

  test "adapter conformance exercises pull credit, global order, and terminal cardinality" do
    batches = successful_batches("conformance")

    descriptor = %Spectre.Inference.Descriptor{
      id: "conformance-inference",
      purpose: :response_generation,
      plan: %Spectre.Prompt.Plan{rendered: "conformance"},
      constraints: %Spectre.Inference.Constraints{}
    }

    messages = Enum.map(batches, &{:conformance, &1})

    assert {:ok,
            %{
              transport: :pull,
              transport_requests: 2,
              transport_items: 2,
              events: 5,
              terminal: :completed
            }} =
             Conformance.run(
               @adapter,
               descriptor,
               messages,
               adapter_opts: [test_pid: self(), batches: batches]
             )
  end

  defp successful_batches(text) do
    split_at = max(div(byte_size(text), 2), 1)
    <<first::binary-size(^split_at), second::binary>> = text

    [
      [
        ProviderEvent.new(:started,
          provider_sequence: 0,
          provider_request_id: "fixture-request"
        ),
        ProviderEvent.delta(first,
          provider_sequence: 1,
          usage: %{input_tokens: 2, output_tokens: 1, total_tokens: 3},
          usage_quality: :provider
        )
      ],
      [
        ProviderEvent.new(:usage,
          provider_sequence: 2,
          usage: %{input_tokens: 2, output_tokens: 2, total_tokens: 4},
          usage_quality: :provider
        ),
        ProviderEvent.delta(second,
          provider_sequence: 3,
          usage: %{input_tokens: 2, output_tokens: 3, total_tokens: 5},
          usage_quality: :provider
        ),
        ProviderEvent.completed(text,
          provider_sequence: 4,
          usage: %{input_tokens: 2, output_tokens: 3, total_tokens: 5},
          usage_quality: :provider
        )
      ]
    ]
  end
end
