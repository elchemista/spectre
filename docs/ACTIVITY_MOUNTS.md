# Mounted Activities

Use `use Spectre.Activity, server: MyApp.Server` to package routes with a
supervised GenServer for each mount. The child owns its assigns, private state,
workers, pending intentions and checkpoint. Use `use Spectre.Activity, routes: true`
for scoped routes that run in the Root. All governed
operations use the Agent's shared GAM Domain and the mount's allowed operations.

Choose an Activity for a reusable part of the conversation, such as billing with
its own pending refund. An exposed Stack Flow runs inside the conversation
owner. To start a fresh execution for each request, register an on-demand
Activity type in the Stack and implement `handle_start/2` in its module. [Reuse a Flow or start an Activity](AGENT_SERVER.md#run-a-background-activity).

## Declare routes, then implement behavior

The example assumes an application Stack named `MyApp.AI` that registers the
governed refund operation. Its parent Agent has a callback module named
`MyApp.SupportServer`. The billing mount uses the `MyApp.BillingServer`
implementation below.

```elixir
# Reusable declaration: the mount name is chosen by each Agent.
defmodule MyApp.BillingActivity do
  use Spectre.Activity,
    id: :billing,
    server: MyApp.BillingServer,
    prompt_root: "priv/billing/prompts"

  flow :billing do
    # Regex is one strategy; the mounting Agent still owns classifiers,
    # embedding, intent dataset, thresholds and routing fallbacks.
    on :refund,
      regex: ~r/^refund$/i,
      semantic_examples: ["I would like my money back"],
      protected: true

    # A different topic can be handled while a refund awaits confirmation.
    on :status, regex: ~r/^billing status$/i
  end
end

defmodule MyApp.SupportAgent do
  use Spectre.Agent, stack: MyApp.AI, server: MyApp.SupportServer
  router strategies: [:regex, :intent_dataset, :embedding, :llm_classifier]

  # This mount may propose only this host operation. It does not grant GAM
  # authority or bypass the operation's existing confirmation requirements.
  activity MyApp.BillingActivity, as: :billing, governed: [:refund]
end

defmodule MyApp.BillingServer do
  use Spectre.Server

  @impl true
  def handle_flow({:billing, :refund}, _input, ctx) do
    # The runtime constructs the Candidate and its consequence presentation.
    propose(ctx, :refund, %{invoice_id: ctx.assigns.invoice_id}, on_result: :refunded)
  end

  def handle_flow({:billing, :status}, _input, ctx), do: respond(ctx, "Checking billing.")
  def handle_flow(:unmatched, _input, ctx), do: respond(ctx, "Which invoice do you mean?")

  @impl true
  def handle_pending(%{kind: :consent} = pending, input, ctx) do
    case String.downcase(String.trim(input.text)) do
      answer when answer in ["yes", "confirm", "confermo", "si", "sì"] ->
        confirm_pending(ctx, pending.id)

      answer when answer in ["no", "cancel", "annulla"] ->
        reject_pending(ctx, pending.id)

      _ ->
        ctx
        |> close_pending_after(pending.id, 120_000, reason: :topic_changed)
        |> route_current_input(suspend: pending.id)
    end
  end

  def handle_pending(pending, input, ctx), do: super(pending, input, ctx)

  @impl true
  def handle_result(:refunded, {:governed, %{outcome: %{status: :succeeded}}}, ctx),
    do: respond(ctx, "Refund completed.")

  def handle_result(tag, result, ctx), do: super(tag, result, ctx)

  # Native OTP callbacks are available too. These callbacks run in this
  # Activity's process, with the same command acquisition and GAM boundaries.
  @impl true
  def handle_info({:invoice_changed, invoice_id}, ctx),
    do: {:noreply, assign(ctx, :invoice_id, invoice_id)}

  def handle_info(message, ctx), do: super(message, ctx)
end
```

The Agent chooses recognition strategies for the mount. `:regex` matches the
declared patterns. `:intent_dataset` can use the Agent's configured dataset.
`:embedding` uses a configured encoder and `semantic_examples:`.
`:llm_classifier` uses the Agent's named LLM classifier. Wire those providers
in the Root Agent or choose just `router strategies: [:regex]` for the literal
demo phrases. [Configure the router](ROUTING.md).

`on :refund` inside `flow :billing` selects the local key `{:billing, :refund}`.
`as: :billing` separately names the mount. `protected: true` requires
confirmation for governed proposals on the refund route. `governed: [:refund]`
limits proposals to that operation within the Root's configured policy.
`:refunded` is the continuation tag chosen by `on_result:` and receives
success or rejection. `prompt_root:` lets the Activity declare its prompt asset
directory. The status route replies with ordinary text.

The custom pending handler accepts both typed responses and the normalized
decision words dispatched by `Server.decide/4`. On another topic, it starts a
120,000 ms closure schedule and reroutes the message after suspending the refund.
`reason: :topic_changed` records why. [Pending intentions and timers](PENDING_LIFECYCLE.md).

`handle_flow` receives local `{flow, intent}` keys. `ctx.routing` retains the
mounted route, including `owner: MyApp.BillingActivity` and `scope: {:activity_mount, :billing}`.
`ctx.activity_mount` identifies the mount even in `init`, `handle_info` and `handle_cast`.
The host identity is unchanged. Root assigns are copied at startup; subsequent
updates are private to each runtime. `private` is never copied or checkpointed.

The Agent keeps all its recognition strategies, online intent collection,
semantic cache and training. Root routing runs once and hands the selected
route to the Activity. Targeted input and an Activity's own `route_current_input`
consider only that mount's routes, including its interrupts and fallbacks.
Root pre-route turn handlers are not run again inside the Activity.

## One Domain, independent runtimes

```text
Application supervision
└── AgentServer
    ├── Automatic GAM boundary / Domain / Sequencer + ledger
    └── Activity supervisor (one_for_one)
        ├── Billing Server.Runtime
        └── Research Server.Runtime

Agent and Activity commands → Server.GAM → same Domain → Act → executor → Outcome
```

The Domain runs separately and is created automatically by the root AgentServer.
Spectre does not create a new Domain or grant when mounting an Activity. The child
receives the same pinned boundary and its mount restrictions; application
`activity_mount_options` cannot replace either.

**All mounted Servers share one GAM Domain.** The child reuses the root's
automatic integration; the application configures `gam:` once when starting the
root AgentServer. Do not start another Domain, copy its ledger, construct a
Activity-specific Host or install another consent ingress for each mount.

| Shared by Agent and mounted Activity Servers | Owned by each Server |
| --- | --- |
| GAM Domain, authority ledger and automatic execution boundary | GenServer mailbox and application callbacks |
| Root identity, configured operation authority and standard ingress | Assigns, workers, result continuations and streams |
| Recorded Evidence, Decisions, Acts, Outcomes and Duties | Pending intentions and their presentation correlation |
| Stack installation and selected supervised runtime resources | Checkpoint under the mount's own key |

The shared ledger retains the originating mount, module, interaction and command
for each Activity proposal. Separate checkpoints preserve local continuations;
they do not create copies of the authority history or independent permission.

Cognition and workers can run concurrently. The kernel orders admission in the
shared ledger; an admitted execution does not hold the Agent mailbox. Existing
GAM rules still determine whether effects can proceed together. The contract
follows the [GAM manifesto](https://spectre.guide/en/governed-act-model).

`governed:` lists the host operation references a mount may propose. With no
explicit list, it defaults to the targets of the existing `bind:` mapping;
with neither, the list is empty. Direct logical `propose` names are resolved
through that mapping. A scoped Kinetic operation must retain its full reference,
for example `{{:activity_mount, :research}, :kinetic, :send_email}` and have a matching
allowed operation entry. Stack registration alone does not authorize an Activity to act.

### Record which Activity proposed an action

The runtime records authenticated invocation Evidence automatically. The record
contains mount, module, interaction, command, operation and Domain/Scope/principal
references. It attributes the proposal; it does not grant authority or constitute
consent. Every Candidate retains this evidence.

The normal presentation/approval path remains unchanged. Timer closure uses the
same lifecycle ingress and coherent checkpoint/journal as the Agent. Closing an
intention does not erase a GAM Duty or imply that an uncertain effect was cancelled.

### Two mounted Activities waiting for consent

Research can prepare an email while Knowledge prepares a memory write. Both
proposals enter the same Domain, but produce separate pending intentions and
Presentations. The UI first acknowledges rendering each exact presentation;
its subsequent decision identifies the originating mount:

```elixir
# Called by the configured consumer after rendering the relevant presentation.
# These references come from the actual presentation events, not from model text.
Spectre.Server.presented(agent, email_presentation_ref)
Spectre.Server.decide(agent, :research, email_presentation_ref, :confirm)

Spectre.Server.presented(agent, memory_presentation_ref)
Spectre.Server.decide(agent, :knowledge, memory_presentation_ref, :reject)
```

Rendering acknowledgement is not consent. The email decision does not approve
the memory write, and swapping a mount or reusing a stale presentation is
rejected. Both histories remain visible through `Spectre.Server.gam_view(agent)`
to an authorized consumer. Only an observed successful Outcome establishes
execution success. The [LiveView showcase](DEMO.md) exercises parallel requests,
isolated confirmations and native Activity messages against this shared Domain.

## Calling and answering mounted Activities

Normal Agent input automatically reaches the Activity whose route matched:

```elixir
{:ok, interaction} = Spectre.Server.input(agent, "refund")
```

A Server callback can delegate work explicitly:

```elixir
def handle_flow({:support, :investigate}, input, ctx) do
  delegate(ctx, :research, input, on_result: :research_started)
end

def handle_result(:research_started, {:delegated, %{activity_mount: :research, interaction: id}}, ctx) do
  assign(ctx, :research_interaction, id) |> respond("Research started.")
end

# The Agent receives correlated output while remaining available for input.
def handle_activity(%{key: :research}, {:output, {:response, interaction, text, _metadata}}, ctx) do
  assign(ctx, :last_research, %{interaction: interaction, text: text})
  |> no_response()
end
```

The consumer receives `{Spectre.Server, agent_pid, {:activity, %{key: mount}, {:output, event}}}`.
`preview` and `preview_end` are relayed directly to that consumer; they do not
run `handle_activity/3` or write the Agent checkpoint for every token. A bounded
history of child process identities preserves stream closure after an Activity
restart. Losing the stream owner cancels its cognitive transport.
Responses and streams retain their child interaction id. Automatic routing also
emits `{:delegated, parent_interaction, %{activity_mount: mount, interaction: child_id}}`
to correlate the original input with the child invocation. A pending notification
is `{:pending, interaction, pending_id}`; inspect `Server.status(activity_mount_pid)` for
its revision, status and full wait information.

In a chat, bind the confirmation controls to the originating Activity:

```elixir
Spectre.Server.input(agent, "yes", activity: :billing)
```

For confirmation buttons, bind the exact pending identity and presentation
revision obtained from the Activity status, so an old button cannot approve a newer
question in the same Activity:

```elixir
Spectre.Server.input(agent, "yes",
  activity: :billing, pending: {pending.id, pending.revision})
```

A missing, resolved or changed wait returns `{:error, :stale_pending}`. The runtime
checks the target again when queued input reaches the callback.

Untargeted input stays with the Agent. It never guesses which Activity an ambiguous
“yes” refers to. `delegate` starts work and cannot manufacture a user-confirmation
turn. Neither acceptance nor an Activity reply is proof that an effect succeeded;
use the governed Outcome.

`handle_activity/3` and consumer notifications use the existing live notification
contract, not durable exactly-once delivery. Root history and memory are not
silently merged with each Activity's conversation. Store or project selected results
explicitly; use `Server.deliver/4` and a host delivery outbox when a downstream
continuation must survive loss of the consumer.

## Lifecycle and recovery

The coordinator monitors each managed Activity process. The Root receives
`handle_activity(identity, {:failed, reason}, ctx)` for a failed execution,
including an unexpected process exit. Use `identity.ref` to report the failed
execution and ask the user how to proceed. A developer can handle the same
event with application-specific recovery logic. To allow a new execution, pass
`restartable: true` to `start_activity/4`, then call `restart_activity(ctx, ref)`
from the parent after failure. The new execution receives a fresh reference
and runs with the original arguments and tool scope. Its identity contains
`retry_of`. Repeated requests against the same failure create a single retry.

Mounted route servers use their mount supervisor's OTP restart policy. The
default `:transient` restarts a crashed service. Set `restart: :temporary`
on a mount to leave it stopped after a crash. The parent can then call
`restart_activity(ctx, ref)` after the user decides to restart it. The failed
temporary mount stays stopped when a supervised Root reattaches to the same
managed session. An explicit cancellation also keeps the mount stopped.

```elixir
{:ok, agent} = Spectre.Server.start_link(
  agent: MyApp.SupportAgent,
  consumer: self(),
  identity: %{subject: "customer-42"},
  gam: [
    storage: {:disk, "var/support/customer-42"},
    operations: %{refund: [confirm: true]}
  ],
  activity_mount_options: %{billing: [init_arg: :billing_session, assigns: %{invoice_id: 42}]}
)

{:ok, billing} = Spectre.Server.activity_server(agent, :billing)
GenServer.cast(billing, :refresh)
```

`activity_mount_options` supplies per-mount `init_arg` and initial `assigns`; it cannot
replace the Domain, identity, consumer or checkpoint. Each Activity has a checkpoint
key `{:spectre_activity_mount, agent_checkpoint_key, mount_id}` in the same coordination
store. It retains scoped routing, pending revisions, inbox and outbox. Its prompt
root and handler module remain independent of the Agent's Server.

Delegation is acquired in the parent's outbox. The command id identifies the
child invocation, with deduplication in the existing bounded inbox window.
A possibly started delegation is not blindly repeated after a parent crash:
its continuation receives `{:activity_mount_unknown, details}` for reconciliation.
Already-started governed effects use the existing GAM journal recovery.
Restored consent remains suspended and requires a fresh presentation.

`Server.cancel(agent)` cancels the Agent's current work; it does not implicitly
cancel delegated Activity work. Resolve its runtime with `activity_server/2` and call
`Server.cancel(activity_mount_pid)` when that is intended. Neither call rolls back an
admitted effect or closes a pending intention; use the pending lifecycle for that.

A replacement coordinator rebinds surviving mount processes in the live
managed session. Their PIDs, execution refs and outstanding wait identities
remain valid. An on-demand Activity whose supervisor dies can end with a
failure. Handle that failure in the parent and use its ref for an eligible retry.
A cold VM restart restores durable coordination and GAM evidence according to
the selected store. Reconcile already-admitted effects under their original IDs.
[AgentServer failure and restart](AGENT_SERVER.md#failure-restart-and-storage-recovery).

A route-only mount dispatches its scoped route to the Agent Server. Its state
and continuations belong to that Server.

See the [nine-package integration](https://github.com/elchemista/spectre_ecosystem/blob/main/integration/stack_tools/README.md) and its
Activity scenario for Lens, Kinetic, Mnemonic, Prism, Beam, Directive, Pulse, Ledger
and Lab running through the same callback/runtime/GAM path.

## Try the process tree interactively

The [LiveView showcase](DEMO.md) runs the Research and Knowledge Activity Servers using all
nine installed packages. It shows pending identities, stream previews, local
email receipts and the shared GAM projection. PostgreSQL stores the history
and checkpoints. Each browser session has its own identity.

## Prompt roots in Activity Servers

`use Spectre.Server, prompt_root: "priv/billing/prompts"` works on a mounted
Activity Server as well as the root Server. The override is bound to that Server's
runtime scope; the root Agent's Server cannot replace another Activity's assets.
Without a Server override, prompts resolve from the Activity declaration as before.
The normal path/symlink containment checks still apply.
