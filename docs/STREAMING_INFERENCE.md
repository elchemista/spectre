# Streaming generation in AgentServer

A Server can show supported public previews while a model is generating, then
handle one consolidated result. The Runtime owns worker lifecycle and the
transport guard. Partial tokens are provisional text, never an executable plan
or evidence that an external action succeeded.

## Generate through a Server callback

```elixir
def handle_flow({:support, :explain}, _input, ctx) do
  generate(ctx, :explain,
    stream: true,
    preview: :auto,
    on_result: :explained)
end

def handle_result(:explained, {:generated, response}, ctx),
  do: respond(ctx, response.text)

def handle_result(tag, result, ctx), do: super(tag, result, ctx)
```

Configure a real `Spectre.Inference.StreamAdapter` and the model binding in
Agent/Stack/runtime options, for example `stream_adapter: MyApp.StreamAdapter`
and `stream_adapter_opts: [...]`. `MyApp.StreamAdapter` is a host implementation,
not a built-in remote provider. Missing capability produces an error; a
synchronous completion is not disguised as a live stream.

`:explain` locates the prompt under the Server's prompt root. `stream: true`
uses the configured streaming adapter. `on_result: :explained` selects this
application callback tag for the consolidated result. The final `super/3`
preserves standard handling for errors and other results.

Start the Server with a `consumer:` to receive correlated preview envelopes:

```elixir
{Spectre.Server, runtime_pid,
 {:preview, interaction_id, generation_id, text}}

{Spectre.Server, runtime_pid,
 {:preview_end, interaction_id, generation_id, :completed}}

{Spectre.Server, runtime_pid,
 {:preview_end, interaction_id, generation_id, {:error, reason}}}
```

Keep both ids when updating a UI; a new generation must not append to an old
preview. The normal generated-result continuation is authoritative. Do not
reconstruct it by concatenating previews, which may deliberately omit content.
Preview completion means generation finished, not that a proposed action ran.

## Usage and latency

Read `response.inference.usage` and `response.inference.latency_ms` in the
generated result. Adapters should send cumulative counters on deltas,
`:usage` events or completion. Spectre keeps the greatest reported value of
each counter, including the final response payload. Missing counters stay
absent and reported zeros are preserved. When the provider omits latency,
the runtime measures elapsed milliseconds. See [production limits](PRODUCTION.md#limit-and-observe-inference)
for budget and telemetry configuration.

## Public text and private model output

The stream worker validates provider events and accumulates the generation.
Sanitization and optional public projection determine what may appear in the
preview lane. `preview: :auto` emits a preview when public projection is
available. `:off` suppresses previews. `:required` rejects a generation whose
configuration cannot safely provide a preview.

The built-in sanitizer suppresses nested `<think>` blocks. If a provider
omits the opening tag, the final sanitizer discards everything through the
unmatched closing tag. For these providers use `preview: :off` because
already delivered chunks cannot be recalled. Generations with a navigation
decoder always suppress previews.

When `planning: true` is requested, previews require an appropriate incremental
`public_projection`; otherwise `:auto` buffers the plan and `:required` rejects
the unsupported preview combination. The application can still receive the
consolidated result. Do not publish raw AL to make a missing projection look
like working streaming.

With explicit Kinetic planning, the consolidated `response.model_output` belongs
to the planner continuation, while public text follows the configured projection
and cleanup. Keep the complete generation object for `kinetic(ctx, response, ...)`;
do not expose private model output as a consumer payload. Configure the public
projection appropriate to mixed model output, or disable previews.

```elixir
def handle_flow({:mail, :compose}, _input, ctx) do
  generate(ctx, :compose,
    stream: true, preview: :off, on_result: :composed)
end

def handle_result(:composed, {:generated, response}, ctx),
  do: kinetic(ctx, response, on_result: :prepared)
```

The fragment requires a Stack-installed Kinetic helper, model/stream adapter and
host action catalog. Kinetic prepares data after consolidation; the resulting
proposal must still pass the concrete host binding and GAM. See [Actions](ACTIONS.md).

## Transport limits and cancellation

The adapter decodes transport and emits normalized provider events. The worker
validates sequence and terminal behavior, bounds normalized batches and output,
and imposes a stall timeout. The default Server stream limits include
`max_output_bytes: 1_000_000` and `stream_stall_timeout: 30_000`.

The adapter receives raw transport/parser bounds under `:spectre_bounds`:
`max_transport_chunk_bytes` and `max_parser_residual_bytes`, each 256,000 by
default. Host options `stream_max_transport_chunk_bytes` and
`stream_max_parser_residual_bytes` override those values. The adapter must enforce
them; an Erlang mailbox is not by itself backpressure.

A pull-capable transport receives one credit at a time. Push transports must
satisfy their declared bounded-push contract. The monitored transport guard
requests cleanup when the generation worker is interrupted, including abrupt
worker death. Remote cancellation remains a request to the provider, not proof
that remote work or an already committed effect was cancelled.

### Releasing a completed transport

The Server stops pulling as soon as the adapter emits a terminal event.
A trailing SSE marker or HTTP terminator can still be in transit at this
point. On a validated completion the guard calls optional `close/2` with
`:completed`. Interrupted streams and rejected completions use `cancel/2`
with `:stream_interrupted`. The guard runs at most one callback in a separate
task with a five-second timeout. Cleanup is best effort, may finish after the
reply and must tolerate a transport that has already closed.

An adapter without `close/2` must release its resources before returning the
completion. Always release resources that require the owning worker there.
For clients such as `:httpc`, a request ID is sufficient for another process
to release the request. An adapter can implement the following callbacks.

```elixir
@impl true
def cleanup_state(%{id: id}), do: %{id: id}

@impl true
def close(%{id: id}, :completed), do: release(id)

@impl true
def cancel(%{id: id}, _reason), do: release(id)

defp release(id) do
  :httpc.cancel_request(id)
  :ok
end
```

Keep `cleanup_state/1` pure and inexpensive. It runs after opening and after
each state update. Both cleanup callbacks receive its return value. The
guard skips unchanged handles, so an accumulating parser can keep its
buffers in the worker. Omitting `cleanup_state/1` preserves full-state
delivery. The conformance runner exercises `close/2` for a completed
fixture and exercises `cancel/2` when `cancel_after?: true` is set. Verify
actual socket release separately, including a delayed last HTTP chunk.

The Server checkpoints coordination, not live transport handles. Unfinished
safe cognitive work may start again after restart. Governed effects reconcile through GAM independently of generation transport state. See [Providers](PROVIDERS.md) for the stream adapter contract and [AgentServer](AGENT_SERVER.md) for recovery.
