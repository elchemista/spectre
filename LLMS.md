# Spectre 0.5.4 guide for application authors

Use **Stack → Agent → Server** for new applications. The Stack installs packages;
the Agent declares recognition; the Server implements callbacks inside the
Runtime's GenServer. An Agent can omit the Stack when using only application
callbacks or a directly configured provider. GAM verifies declared effects. Start with
[Getting started](docs/GETTING_STARTED.md) and [Server](docs/AGENT_SERVER.md).

## Generate and extend the supported shape

```sh
mix spectre.gen.agent MyApp.SupportAgent
```

Put routes and recognition examples in the Agent, behavior in `handle_flow/3`,
continuations in `handle_result/3` and conversation policy in `handle_pending/3`.
Use ordinary OTP tuples for native callbacks, with Context as state. The callback
module does not need a second application GenServer.

`Spectre.Server.input/3` returns an interaction ID. Replies and previews arrive
as asynchronous consumer events. `Spectre.summon/1` selects Server ownership
when the Agent has a `server:` binding. The host supplies authenticated identity;
a subject ID alone is not authentication.

## Context and commands

- `ctx.assigns`: portable application state, included in checkpoints.
- `ctx.private`: volatile process references, excluded from checkpoints.
- Identity, routing, pending and Agent fields: runtime views, not mutable authority.

Return the Context produced by helpers such as `respond`, `generate`, `classify`,
`propose`, `await_input` and `call_actor`. `on_result:` names an application
continuation tag. A flow key comes from the Agent declaration, a tool reference
from the Stack and a result tag from the command. `call_tool` takes the
installation and operation pair. Select `tools: MyApp.AI` to generate helpers
such as `kinetic` from installed package declarations. Keep live provider clients
in runtime resources. [Command signatures and defaults](docs/SERVER_CALLBACKS.md).

```elixir
def handle_result(:drafted, {:generated, response}, ctx),
  do: kinetic(ctx, response, on_result: :prepared)

def handle_result(:prepared, {:prepared, %{actions: [proposal]}}, ctx) do
  propose(ctx, proposal.operation, proposal.args,
    proposal_metadata: proposal.metadata, on_result: :sent)
end
```

This fragment requires configured model/Kinetic adapters, prompts and allowed
registered effects. Parse consolidated output once; partial streaming tokens are
not executable proposals. See [Stack tools](docs/STACK_TOOLS.md) and
[Actions](docs/ACTIONS.md).

## Route entry and approval

Set `entry_policy :free` (the default), `:governed` (GAM admission) or
`:confirm` (GAM and user approval) on the Agent. Override with `entry_policy:`
on a flow, nested flow, `on` or `interrupt`. Inspect the result with
`mix spectre.routes MyApp.SupportAgent --tree`. A route refusal reaches
`handle_result(:entry, {:error, {:entry_denied, reason}}, ctx)`. A refused
`navigate/3` uses its own continuation tag. Keep effect approval separate
with `protected: true` or an operation policy.
[Entry policies](docs/ROUTING.md#entry-policies) · [Terminal demo](docs/EXAMPLES.md#approve-or-reject-route-entry).

## Conversational flow navigation

Use `navigation: [description: text, prompt: ref]` on a local Agent flow.
`mode: :push` suspends the previous topic. For model-led changes use
`generate(ctx, ctx.navigation.prompt, navigation: MyDecoder, on_result: :chat)`.
Accept a decoded `{:navigate, move}` with `navigate(ctx, move)`. Continue
from `{:navigated, name}` with the updated Context. [Routing and example](docs/ROUTING.md#conversational-flow-navigation).

## Recognition and pending input

Prefer `strategies:`, `:intent_dataset`, `:local_classifier`, `semantic_examples:`,
`collect_intent:` and `dataset_lookup:`. Classifiers and response models can differ.
Handle no match and ambiguity through `handle_flow(:unmatched, input, ctx)` using
`ctx.routing.reason`. An `:understand` prompt is application-defined.

Explicit replies use the target wait ID and revision. Generic input can match
an owned wait, reach the foreground pending handler or continue to routing.
GAM decisions address an exact Presentation. Use the documented
suspend/resume/expiry helpers for topic changes. Collection, review, embeddings
and classifier training are separate steps; collected examples are not verified
truth. See [Routing](docs/ROUTING.md), [Training](docs/TRAINING.md) and
[Pending lifecycle](docs/PENDING_LIFECYCLE.md).

## Open chat, Activities and package authoring

For open chat, route ordinary messages to `generate(ctx, :chat)`. A developer
can start an Activity explicitly from a route, or install Directive with
`chat: [model: MyApp.MissionInterpreter]` to interpret goals and controls in
chat. An ordinary turn can pass through to the Agent router. The Root validates
each Activity command against the Stack and scope.

Use `signal_activity` to send a child a control and `message_parent` for an
application message in the other direction. The parent handles failures via
`handle_activity/3`. A failed on-demand execution started with `restartable: true`
can be retried by ref. [Chat mission walkthrough](README.md#open-chat-with-directive-missions) ·
[Concurrent Elixir example](docs/EXAMPLES.md#two-parcel-cases-in-one-conversation).

Package authors implement `Spectre.Stack.Installable` and can declare services,
tools, flows and Activity types in `integration/1`. The Agent exposes selected
flow scopes. Use the package callback `child_specs/2` for shared resources
owned by the Stack runtime. Register governed effects via `effects/1`.
[Integration contract](docs/STACK.md#typed-package-integrations).

## Authority and persistence

Configure identity, allowed operations and storage on the root Server. Installations,
routes, models and `protected: true` do not grant execution authority. Freeze
concrete arguments, obtain actual presentation acknowledgement and a separate
human choice, then let GAM verify admission. An observed Outcome is separate from
admission; uncertain effects require reconciliation.

Mounted Activities with `server:` have independent GenServers and state while sharing the
root Domain. Mount `governed:` references restrict existing authority. External
approval uses the same requesting Domain; the receiving agent mediates the human
choice. Pulse delivery acceptance never implies consent.

RAM-only operation remains valid. Ledger can persist canonical history,
coordination and per-record Domain projections. A fresh RAM recovery Domain cannot
reuse previous grants or consent. `payload_store` lets the application choose
content retention, references, encryption and backend through two callbacks.

Read [Managed GAM](docs/MANAGED_GAM.md), [mounted Activities](docs/ACTIVITY_MOUNTS.md),
[External approval](docs/EXTERNAL_APPROVALS.md), [Domain storage](docs/DOMAIN_STORAGE.md)
and [Payload storage](docs/PAYLOAD_STORAGE.md) for these contracts.

## Examples and migration

[Examples](docs/EXAMPLES.md) links executable workflows. [Demo](docs/DEMO.md) describes the LiveView application. To port an Instance application and its stored data, see [Migration](docs/MIGRATING_TO_0_4.md) and the [current public APIs](docs/PUBLIC_API.md).
