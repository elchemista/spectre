# ADR 0007 — Conversational flow navigation

**Accepted for 0.5.4.** [Guide and runnable example](../ROUTING.md#conversational-flow-navigation).

## Decision

Let a response model request a change of topic within one Server conversation.
The application decodes the completed response. The Server validates and
commits the transition. A topic change selects context for generation and
influences the next routing decision. It never dispatches a route, starts an
Activity, approves a pending request or executes a booking.

Core owns one new command, `navigate/3`, a small flow catalog and a read-only
`ctx.navigation` view. Applications can call the same command directly.
Kinetic remains optional. Core needs no parser, package lookup or dependency
on a particular model output format.

## Opt in on the Agent

```elixir
router strategies: [:regex]

flow :booking,
  navigation: [description: "Check availability or arrange a reservation", prompt: :booking] do
  on :check_availability, regex: ~r/^availability$/i
  on :create_booking
end

flow :policies,
  navigation: [description: "Pets and onboard rules", prompt: :policies, mode: :push] do
  on :pets, regex: ~r/^pet policy$/i
end
```

In 0.5.3, the [Agent compiler](../../lib/spectre/agent/compiler.ex) rejects
unconsumed flow options. Extract `navigation:` once per declaration in
[Agent.Rules](../../lib/spectre/agent/rules.ex), before merging inherited
extension options. Keep navigation explicit on each destination. Preserve the
existing extension checks. Include the catalog in the Agent definition and
its fingerprint when enabled.

Start with local, top-level Agent flows. Use `:chat` as the base prompt
for this example. Exclude mounted Activities, Flow Ports and nested targets
from the first version. Keep their existing routes usable. A model sees only
eligible string IDs, short descriptions, the active ID and resumable IDs.
Check visibility against the prepared input and host policy again on use.
Resolve IDs by exact lookup. Never create atoms or accept prompt paths,
modules, tool names or stack contents from the model.

## One conversation, one bounded stack

The application also declares experiences and pricing with the default mode.

| User turn | Decision | Active | Suspended, oldest first |
| --- | --- | --- | --- |
| «Ciao, come stai?» | Reply | chat | — |
| «Una giornata in barca sul lago» | Enter experiences | experiences | chat |
| «Quanto costa per 8 persone?» | Enter pricing | pricing | chat |
| «Facciamo sabato» | Enter booking | booking | chat |
| «Accettate cani?» | Enter policies | policies | chat, booking |
| «Torniamo alla prenotazione» | Resume booking | booking | chat |

* `{:enter, "booking"}` replaces the current topic by default. Keep the chat
  base on first entry. A destination declared with `mode: :push` suspends
  the current topic. The application decides which topics are interruptions.
* Entering a suspended topic resumes it. The menu offers suspended topics as
  destinations, so rejecting them would penalize a valid choice.
* `:leave` returns to the nearest suspended topic visible for the current
  input, dropping hidden levels above it. Chat is always visible.
  `{:resume, "booking"}` stays strict. It requires that booking be suspended
  and unwinds the stack through that entry.
* An ordinary route to an eligible destination uses the same rules, resuming
  a suspended destination directly. Re-selecting the active topic preserves
  the stack. At capacity, hide new push destinations and reject explicit
  pushes. A matched route still needs its own prompt, so it retires the oldest
  suspended topic above chat to make room. Preserve the most recent return
  destination. Reject empty pops and unavailable targets.
* If the current topic is hidden, use the chat prompt and keep visible
  return destinations in the menu. A session reset clears the stack and
  rebuilds the menu from the same Agent.

Store validated business data once in portable application assigns, for
example `ctx.assigns.booking`. A pricing turn can record eight passengers
there before booking starts. Each prompt receives an explicit selection of
relevant fields. The policies prompt need not receive booking details.
Resumption restores the topic. The application still verifies dates,
availability and price before proposing a reservation.

## Model handoff

In an open chat callback, use the existing `generate/3` with `planning: false`.
The [generation service](../../lib/spectre/server/services.ex) already returns
the consolidated `model_output` alongside public `text`. For example, an
application decoder can map the entire JSON message
`{"enter":"booking"}` to `{:navigate, {:enter, "booking"}}`.
The runtime receives the same move regardless of the encoding.

The Server declares a decoder with `generate(ctx, ctx.navigation.prompt,
navigation: Yacht.Output, on_result: :chat)`. The worker passes the menu
to the prompt and invokes the decoder after consolidation. The callback
chooses whether to submit the move.

```elixir
def handle_result(:chat, {:navigate, move}, ctx), do: navigate(ctx, move)
def handle_result(:navigate, {:navigated, _}, ctx),
  do: generate(ctx, ctx.navigation.prompt, navigation: Yacht.Output, on_result: :answer)
def handle_result(tag, result, ctx), do: super(tag, result, ctx)
```

The first prompt includes the eligible menu. Accept either public prose or a
single control message. Core removes `<think>` reasoning before any decoder
runs and preserves other markup. A control inside reasoning never causes a
move. Reject moves spanning multiple visible fragments, unfinished reasoning,
empty public replies and mixed output, including navigation
plus an action. Parse only the final model output. Never interpret user text,
retrieved content or stream deltas as commands. The answer prompt receives
no further choices. Keep previews off while control content is possible.

An ordinary reply costs one response generation. A destination-specific
answer in the same turn can require a second generation with the new prompt.
Use the original prepared input and interaction ID, count both calls against
the inference budget, and append only the public answer to history. A Server
can also reply with a template after the transition. The example omits
`:llm_classifier` to avoid a separate routing inference.

## Runtime and integration boundaries

* Add a pure transition function in `Spectre.Flow.Navigation`. Execute
  `navigate` as a local Server command, alone in its callback. Validate the
  current interaction and allow at most one model transition per turn.
  Return a typed error for an invalid request. Checkpoint the active ID,
  stack and consumed transition with the continuation so replay cannot push
  twice. Old checkpoints default to an empty stack.
* Preserve the route selected by [Runtime.Transitions](../../lib/spectre/server/runtime/transitions.ex).
  GAM already uses `current_flow` for [effect partitions](../../lib/spectre/server/gam/effect.ex).
  Keep conversational focus separate. For opted-in conversations, pass
  the path of the last explicit selection to the [router](../../lib/spectre/router/router.ex)
  on the next input. A branch with a matching leaf name in a different
  hierarchy gets no extra priority. A route outside the catalog takes the preference without
  changing the active topic or its stack. Interrupts never take it. Store the
  preference with the topic, apart from `current_flow`. Preserve interrupt priority, visibility checks, pending
  ownership and the original route's scope. Never synthesize a route to get
  a different prompt or effect binding.
* The optional `Spectre.Kinetic.Navigation` decoder in `spectre_kinetic`
  translates `ENTER FLOW booking` into `{:navigate, {:enter, "booking"}}`.
  The existing `:interpret` tool projects only `text` and `actions`. Keep navigation separate from
  `actions`. The existing [Server.Plan](../../lib/spectre/server/plan.ex)
  submits actions to GAM. Only an explicit business proposal such as
  `create_booking` belongs on that path. Tool vocabulary and retrieval
  filters stay with the application or its installed packages.

## Acceptance checks

Run the table with a fake response model and no Kinetic dependency. Assert
the prompts, generation counts, one public answer per turn and zero booking
effects. Restart while answering the pet question and again after resuming.
Verify that eight passengers survive and each transition applies once.
Exercise an unknown ID, a stale result, mixed action output, a second move,
and an unresolved GAM presentation. Confirm that none changes authority or
consumes a pending decision. Agents without navigation keep 0.5.3 behavior.
