defmodule Spectre.Server.Stream do
  @moduledoc false
  alias Spectre.Inference.{ProviderEvent, ProviderProtocol, StreamAdapter, StreamSanitizer}
  alias Spectre.Inference.Usage
  alias Spectre.Server.{InferenceBudget, PublicProjection, Runtime, TransportGuard}
  alias Spectre.Server.Runtime.Notifications

  def run(prepared, request, context, opts) do
    started_at = System.monotonic_time(:millisecond)

    with {:ok, adapter, adapter_opts} <- stream_binding(opts),
         {:ok, capabilities} <-
           StreamAdapter.validate(adapter, prepared.selection.level, adapter_opts),
         :ok <- InferenceBudget.stream_capabilities(capabilities),
         {:ok, preview?} <- preview(request, opts),
         {:ok, projection} <- PublicProjection.open(Keyword.get(opts, :public_projection)),
         {:ok, sanitizer} <- StreamSanitizer.new(opts),
         {:ok, transport} <- open(adapter, prepared, adapter_opts, opts) do
      guard = TransportGuard.start(adapter, transport, context, prepared.descriptor.id)

      state = %{
        guard: guard,
        adapter: adapter,
        transport: transport,
        capabilities: capabilities,
        outstanding: false,
        text: "",
        sanitizer: sanitizer,
        projection: projection,
        sequence: nil,
        started: false,
        started_at: started_at,
        usage: %Usage{},
        usage_fields: [],
        usage_quality: nil,
        bytes: 0,
        max_bytes: Keyword.get(opts, :max_output_bytes, 1_000_000),
        preview?: preview?,
        buffered_preview: "",
        context: context,
        generation: prepared.descriptor.id,
        stall_timeout: Keyword.get(opts, :stream_stall_timeout, 30_000)
      }

      try do
        loop(state)
      catch
        kind, reason ->
          TransportGuard.finish(guard, {:error, :stream_interrupted})
          :erlang.raise(kind, reason, __STACKTRACE__)
      else
        result ->
          TransportGuard.finish(guard, result)
          result
      end
    end
  end

  # Never let a malformed open reply masquerade as a completed inference.
  defp open(adapter, prepared, adapter_opts, opts) do
    case adapter.open(prepared.descriptor, open_opts(prepared, adapter_opts, opts)) do
      {:ok, transport, metadata} when is_map(metadata) -> {:ok, transport}
      {:error, _} = error -> error
      _ -> {:error, :invalid_stream_open}
    end
  end

  defp stream_binding(opts) do
    case Keyword.get(opts, :stream_adapter) do
      {module, adapter_opts} when is_atom(module) and is_list(adapter_opts) ->
        {:ok, module, adapter_opts}

      module when is_atom(module) and not is_nil(module) ->
        {:ok, module, Keyword.get(opts, :stream_adapter_opts, [])}

      _ ->
        {:error, {:streaming_unsupported, :adapter}}
    end
  end

  defp preview(request, opts) do
    planner_safe? = not request.planning or not is_nil(Keyword.get(opts, :public_projection))

    case request.preview do
      :off -> {:ok, false}
      :auto -> {:ok, planner_safe?}
      :required when planner_safe? -> {:ok, true}
      :required -> {:error, {:preview_unsupported, :planner_cleaner_not_incremental}}
      _ -> {:error, :invalid_preview_mode}
    end
  end

  defp open_opts(prepared, adapter_opts, opts) do
    prepared.provider_opts
    |> Keyword.merge(adapter_opts)
    |> Keyword.put(:model, prepared.selection.model)
    |> Keyword.put(:spectre_bounds,
      max_transport_chunk_bytes: Keyword.get(opts, :stream_max_transport_chunk_bytes, 256_000),
      max_parser_residual_bytes: Keyword.get(opts, :stream_max_parser_residual_bytes, 256_000)
    )
  end

  defp loop(state) do
    case demand(state) do
      {:error, _} = error ->
        error

      {:ok, state} ->
        receive do
          message ->
            case state.adapter.handle_transport(message, state.transport) do
              {:ignore, transport} ->
                loop(update_transport(state, transport))

              {:ok, events, transport} ->
                state = update_transport(state, transport)

                with :ok <- ProviderProtocol.validate_batch(events, 128),
                     {:ok, state, terminal} <-
                       events(%{state | outstanding: false}, events) do
                  if terminal, do: terminal, else: loop(state)
                end

              {:error, reason, transport} ->
                TransportGuard.update(state.guard, transport)
                {:error, reason}

              other ->
                {:error, {:invalid_stream_transport_reply, other}}
            end
        after
          state.stall_timeout -> {:error, :provider_stall_timeout}
        end
    end
  end

  defp update_transport(state, transport) do
    guard = TransportGuard.update(state.guard, transport)
    %{state | guard: guard, transport: transport}
  end

  defp demand(%{outstanding: false} = state) do
    if MapSet.member?(state.capabilities, :pull_transport) do
      case state.adapter.request_transport_item(state.transport) do
        {:ok, transport} ->
          {:ok, update_transport(%{state | outstanding: true}, transport)}

        {:error, _} = error ->
          error
      end
    else
      {:ok, state}
    end
  end

  defp demand(state), do: {:ok, state}

  defp events(state, events) do
    Enum.reduce_while(events, {:ok, state, nil}, fn event, {:ok, state, nil} ->
      case event(state, event) do
        {:ok, _, _} = result -> {:cont, result}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp event(state, %ProviderEvent{} = event) do
    with :ok <- ProviderProtocol.validate_sequence(state.sequence, event.provider_sequence) do
      state = %{
        state
        | sequence: ProviderProtocol.next_sequence(state.sequence, event.provider_sequence)
      }

      usage = Usage.merge(state.usage, event.usage)
      fields = Enum.uniq(event.usage_fields ++ state.usage_fields)

      with :ok <- progress(state.usage, usage) do
        consume(
          %{
            state
            | usage: usage,
              usage_fields: fields,
              usage_quality: event.usage_quality || state.usage_quality
          },
          event
        )
      end
    end
  end

  defp progress(usage, usage), do: :ok
  defp progress(_previous, usage), do: InferenceBudget.progress(usage)

  defp consume(%{started: true}, %ProviderEvent{kind: :started}),
    do: {:error, :duplicate_provider_started}

  defp consume(state, %ProviderEvent{kind: :started}), do: {:ok, %{state | started: true}, nil}
  defp consume(state, %ProviderEvent{kind: :usage}), do: {:ok, state, nil}

  defp consume(state, %ProviderEvent{kind: :delta, payload: chunk}) do
    if state.bytes + byte_size(chunk) > state.max_bytes do
      {:error, :provider_stream_overflow}
    else
      with {:ok, clean, sanitizer} <- StreamSanitizer.push(state.sanitizer, chunk),
           {:ok, public, projection} <- PublicProjection.push(state.projection, clean) do
        buffered = preview_delta(state, public)

        {:ok,
         %{
           state
           | text: state.text <> chunk,
             buffered_preview: buffered,
             bytes: state.bytes + byte_size(chunk),
             sanitizer: sanitizer,
             projection: projection
         }, nil}
      end
    end
  end

  defp consume(state, %ProviderEvent{kind: :completed, payload: response}) do
    usage = Usage.merge(state.usage, response.usage)

    with :ok <- progress(state.usage, usage),
         {:ok, clean, _sanitizer} <- StreamSanitizer.finish(state.sanitizer),
         {:ok, trailing, projection} <- PublicProjection.push(state.projection, clean),
         {:ok, finish} <- PublicProjection.finish(projection),
         true <- byte_size(response.text) <= state.max_bytes,
         true <- response.text == state.text or state.text == "" do
      emit(state, state.buffered_preview <> trailing <> finish)
      latency = response.latency_ms || System.monotonic_time(:millisecond) - state.started_at
      response = %{response | latency_ms: latency}
      {:ok, state, {:ok, merge_usage(response, state)}}
    else
      false -> {:error, :provider_terminal_text_mismatch}
      {:error, _} = error -> error
    end
  end

  defp consume(_state, %ProviderEvent{kind: :failed, payload: reason}), do: {:error, reason}

  defp merge_usage(response, state) do
    values = Usage.merge(state.usage, response.usage)
    # An empty counter struct is also the default on events with no usage.
    # Preserve the distinction between absent data and a reported zero.
    counters =
      Enum.reduce(Usage.to_map(values), response.usage, fn {key, value}, acc ->
        string = Atom.to_string(key)

        cond do
          Map.has_key?(acc, string) ->
            acc |> Map.delete(string) |> Map.put(key, value)

          value > 0 or key in state.usage_fields or Map.has_key?(acc, key) ->
            Map.put(acc, key, value)

          true ->
            acc
        end
      end)

    quality = state.usage_quality

    metadata =
      if quality,
        do: Map.put_new(response.metadata, :usage_quality, quality),
        else: response.metadata

    %{response | usage: counters, metadata: metadata}
  end

  # A local Root consumer may read much more slowly than a pull adapter.
  # Coalesce only sanitized public text. Flush on recovery, at the end, or
  # before retaining more than the generation budget for an expanding projector.
  defp preview_delta(%{preview?: false}, _text), do: ""
  defp preview_delta(state, ""), do: state.buffered_preview

  defp preview_delta(%{context: %{consumer: pid} = context} = state, text) when is_pid(pid) do
    buffered = state.buffered_preview <> text

    if context[:activity_output] != nil or byte_size(buffered) >= state.max_bytes or
         Notifications.output_consumer_ready?(pid) do
      emit(state, buffered)
      ""
    else
      buffered
    end
  end

  defp preview_delta(_, _), do: ""

  defp emit(
         %{
           preview?: true,
           context: %{consumer: consumer, interaction: id} = context,
           generation: generation
         },
         text
       )
       when is_pid(consumer) and text != "" do
    Runtime.notify_service(context, {:preview, id, generation, text})
  end

  defp emit(_state, _text), do: :ok
end
