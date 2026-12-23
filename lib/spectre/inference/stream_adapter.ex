defmodule Spectre.Inference.StreamAdapter do
  @moduledoc """
  Provider-neutral streaming contract owned by the Spectre core.

  Pull adapters should request at most one transport item per
  `request_transport_item/1` call. Push adapters must declare both
  `:push_transport` and `:bounded_push_transport`: the adapter owns the bound
  between its producer and the session mailbox, while Spectre independently
  bounds normalized events inside the session. Declaring only
  `:push_transport` is rejected because an Erlang mailbox is not itself a
  backpressure mechanism.

  Report cumulative usage for one attempt. AgentServer takes the maximum of
  each reported counter across events and the terminal payload. Explicit zero
  counters matter for budget enforcement. AgentServer does not resume a
  provider stream automatically.

  An adapter declaring `:cost_usage` promises an authoritative cumulative cost
  in the units configured by the host. A Server with a cost budget requires
  that capability and a reported cost. The provider may already have incurred
  charges by the time a limit is crossed.

  Transport callbacks run in the generation worker and must return promptly.
  The Server monitors this worker. Its guard runs one best-effort cleanup
  callback in a separate task with a five-second timeout. Interrupted or
  rejected streams use `cancel/2`. A validated completion uses the optional
  `close/2` with reason `:completed`. Neither callback changes the final reply.
  Both must tolerate an already released transport.

  After the terminal event Spectre requests no further items. Without
  `close/2`, release any connection, helper process or unread body before
  returning the completion. Resources tied to the worker itself must also
  be released there. An adapter with growing parser state can implement
  `cleanup_state/1` to send just a small handle to the guard. Both cleanup
  callbacks then receive this handle instead of the full adapter state.

  Provider data is always delivered through the session mailbox. `open/2` and
  `resume/3` run in that session process, so `self()` is the destination an
  asynchronous transport helper must retain. Pull and push capabilities
  describe demand, not an alternative delivery channel.

  Prefer monitors for transport helpers. Return `{:ignore, state}` for
  unrelated or expected messages. A helper failure that invalidates the
  transport should be returned as an error.

  `handle_transport/2` must return `{:ignore, state}` only for a mailbox
  message that did not consume the outstanding pull item. A consumed transport
  item that yields no logical events returns `{:ok, [], state}` so Spectre can
  request the next item without allowing two requests in flight.

  Spectre passes positive adapter-owned limits under the `:spectre_bounds`
  keyword option to `open/2` and `resume/3`. The values below are defaults,
  not constants an adapter should copy:

      spectre_bounds: [
        max_transport_chunk_bytes: 256_000,
        max_parser_residual_bytes: 256_000
      ]

  Every adapter must enforce both limits before retaining bytes and fail with
  `:provider_stream_overflow`; it must never truncate or drop provider text.
  Applications can override the resolved values with
  `:stream_max_transport_chunk_bytes` and
  `:stream_max_parser_residual_bytes` on an inference.
  The conformance runner requires `conformance_fixture/4`. It supplies a
  deterministic binary larger than the selected bound; the adapter wraps that
  binary in its real transport-message shape and returns isolated parser state.
  The runner then invokes `handle_transport/2` and requires the overflow reply.

  Delta payloads are binary transport fragments. They need not end on a UTF-8
  codepoint boundary; Spectre incrementally reassembles and validates UTF-8
  before yielding public `StreamEvent` values.

  `ProviderEvent.provider_sequence` is optional only for an entirely
  unnumbered attempt. Once any event supplies a non-negative sequence, every
  later event -- including usage and terminal events -- must supply exactly
  the next integer. Mixing numbered deltas with unnumbered usage is rejected
  as `:provider_sequence_violation`.

  Provider packages can run `Spectre.Inference.StreamAdapter.Conformance`
  against deterministic transport fixtures without depending on ExUnit.
  """

  @type adapter_state :: term()
  @type descriptor :: Spectre.Inference.Descriptor.t()
  @type provider_metadata :: map()
  @type conformance_bound :: :transport_chunk | :parser_residual

  @doc "Returns the profile's stream capabilities using the configured adapter options."
  @callback capabilities(term(), keyword()) :: MapSet.t(atom())

  @doc "Opens a transport using the selected inference descriptor and returns adapter state and metadata."
  @callback open(descriptor(), keyword()) ::
              {:ok, adapter_state(), provider_metadata()} | {:error, term()}

  @doc "Requests one item from a pull transport and returns the updated adapter state."
  @callback request_transport_item(adapter_state()) ::
              {:ok, adapter_state()} | {:error, term()}

  @doc "Projects an owned mailbox message into normalized provider events and updated adapter state."
  @callback handle_transport(term(), adapter_state()) ::
              {:ok, [Spectre.Inference.ProviderEvent.t()], adapter_state()}
              | {:ignore, adapter_state()}
              | {:error, term(), adapter_state()}

  @doc """
  Optionally extracts a small, process-independent handle for cleanup.
  This pure, nonblocking function runs after open and every state update.
  The handle must be sufficient to cancel or close the latest request.
  """
  @callback cleanup_state(adapter_state()) :: term()

  @doc "Optionally releases the latest cleanup handle after a validated completion."
  @callback close(term(), :completed) :: :ok | {:error, term()}

  @doc "Cancels an unfinished transport using the latest cleanup handle or full adapter state."
  @callback cancel(adapter_state(), term()) :: :ok | {:error, term()}

  @doc "Optionally resumes an attempt using its saved provider continuation and adapter options."
  @callback resume(descriptor(), term(), keyword()) ::
              {:ok, adapter_state(), provider_metadata()} | {:error, term()}

  @doc "Optionally asks the provider to resolve an uncertain attempt from its saved reference."
  @callback reconcile(descriptor(), term(), keyword()) ::
              {:ok, term()} | :pending | :not_found | {:error, term()}

  @doc """
  Builds an isolated, oversized fixture for the conformance runner.

  The second argument is a runner-owned binary whose byte size is one greater
  than the configured bound. The fixture must incorporate it as the raw
  transport chunk or incomplete parser fragment named by the first argument.
  The returned message and adapter state are passed directly to
  `handle_transport/2`. Provider packages claiming stream conformance must
  implement both bound kinds and make that call return
  `{:error, :provider_stream_overflow, state}`. This callback is test-only and
  is not required by runtime capability negotiation.
  """
  @callback conformance_fixture(conformance_bound(), binary(), descriptor(), keyword()) ::
              {:ok, term(), adapter_state()} | {:error, term()}

  # Push transports receive provider-owned messages and therefore have no
  # demand callback. Validation still requires this callback for every adapter
  # that declares `:pull_transport`.
  @optional_callbacks cleanup_state: 1,
                      close: 2,
                      request_transport_item: 1,
                      resume: 3,
                      reconcile: 3,
                      conformance_fixture: 4

  @transport_capabilities [:pull_transport, :push_transport]

  @doc "Validates the adapter's declared capabilities and the callbacks they require."
  @spec validate(module(), term(), keyword()) :: {:ok, MapSet.t(atom())} | {:error, term()}
  def validate(adapter, profile, opts \\ []) when is_atom(adapter) and is_list(opts) do
    cond do
      not Code.ensure_loaded?(adapter) ->
        {:error, {:stream_adapter_not_loaded, adapter}}

      not function_exported?(adapter, :capabilities, 2) ->
        {:error, {:stream_adapter_callback_missing, adapter, :capabilities, 2}}

      true ->
        validate_declared_capabilities(adapter, profile, opts)
    end
  rescue
    exception -> {:error, {:stream_adapter_exception, adapter, exception.__struct__}}
  catch
    kind, reason -> {:error, {:stream_adapter_failure, adapter, kind, reason_class(reason)}}
  end

  defp validate_declared_capabilities(adapter, profile, opts) do
    case adapter.capabilities(profile, opts) do
      %MapSet{} = capabilities ->
        with true <- MapSet.member?(capabilities, :stream),
             :ok <- validate_transport_mode(capabilities),
             :ok <- validate_push_bound(capabilities),
             :ok <- validate_callbacks(adapter, capabilities) do
          {:ok, capabilities}
        else
          false -> {:error, {:streaming_unsupported, :adapter_capability}}
          {:error, _reason} = error -> error
        end

      value ->
        {:error, {:invalid_stream_adapter_capabilities, adapter, value_class(value)}}
    end
  end

  defp validate_transport_mode(capabilities) do
    case Enum.filter(@transport_capabilities, &MapSet.member?(capabilities, &1)) do
      [_one] -> :ok
      [] -> {:error, {:streaming_unsupported, :transport}}
      _both -> {:error, :ambiguous_stream_transport_mode}
    end
  end

  defp validate_push_bound(capabilities) do
    if MapSet.member?(capabilities, :push_transport) and
         not MapSet.member?(capabilities, :bounded_push_transport) do
      {:error, {:streaming_unsupported, :unbounded_push_transport}}
    else
      :ok
    end
  end

  defp validate_callbacks(adapter, capabilities) do
    required = [open: 2, handle_transport: 2, cancel: 2]

    required =
      if MapSet.member?(capabilities, :pull_transport),
        do: required ++ [request_transport_item: 1],
        else: required

    required =
      required
      |> maybe_require_callback(capabilities, :resume, {:resume, 3})
      |> maybe_require_callback(capabilities, :reconcile, {:reconcile, 3})

    case Enum.find(required, fn {function, arity} ->
           not function_exported?(adapter, function, arity)
         end) do
      nil -> :ok
      {function, arity} -> {:error, {:stream_adapter_callback_missing, adapter, function, arity}}
    end
  end

  defp maybe_require_callback(required, capabilities, capability, callback) do
    if MapSet.member?(capabilities, capability),
      do: required ++ [callback],
      else: required
  end

  defp value_class(value) when is_map(value), do: :map
  defp value_class(value) when is_list(value), do: :list
  defp value_class(value) when is_tuple(value), do: :tuple
  defp value_class(value) when is_atom(value), do: :atom
  defp value_class(_value), do: :other

  defp reason_class(reason) when is_atom(reason), do: reason
  defp reason_class({reason, _detail}) when is_atom(reason), do: reason
  defp reason_class(_reason), do: :error
end
