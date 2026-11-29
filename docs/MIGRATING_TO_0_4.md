# Migrating to Spectre 0.5.0

## Upgrade an existing AgentServer

The dependency constraint `~> 0.4.1` stays within the 0.4 series. Change it to
`~> 0.5.0` when your application and companion packages are ready for the new
API. Pin `{:spectre, "== 0.4.1"}` to keep running that exact release.

In 0.5.0, AgentServer owns the conversation. An Activity can be mounted when the
Agent starts or created on demand with a goal and an execution reference. Port
these public names in the application and its installed packages.

| In 0.4.1 | In 0.5.0 |
| --- | --- |
| `use Spectre.Skill, server: MyApp.Server` | `use Spectre.Activity, server: MyApp.Server` for a process-backed mount. Use `use Spectre.Activity, routes: true` for reusable routes handled in the Root. |
| `skill Billing, as: :billing` | `activity Billing, as: :billing` on the Agent. Keep its operation restrictions. |
| `Server.skill_server(root, :billing)` | `Server.activity_server(root, :billing)` for the mounted PID. |
| `skill_options:`, `ctx.skill`, `{:skill, key}` | `activity_mount_options:`, `ctx.activity_mount`, `{:activity_mount, key}`. Update scoped route keys and any patterns in callbacks. |
| `Server.input(root, text, skill: :billing)` | `Server.input(root, text, activity: :billing)`. For a specific wait include `pending: {id, revision}`. |
| `handle_skill/3` and skill consumer events | `handle_activity(identity, event, ctx)` and `{Spectre.Server, root, {:activity, identity, event}}`. Match `identity.key` for a mount and `identity.ref` for one execution. Mounted responses appear as `{:output, event}`. |
| Built-in Morph or Instance/Run/Work/Vigil | Move conversational state into Server callbacks. Implement independently running work as Activities. Keep the previous dependency lock for applications that need the retired runtimes. |

An existing on-demand Activity can keep its `handle_start/2` implementation.
To opt in to human-directed recovery, start it with `restartable: true`, report
`{:failed, reason}` in `handle_activity/3` and call `restart_activity(ctx, ref)`
when a retry is requested. Storage integrations use `Spectre.Server.Store` and
the `Spectre.GAM.History`, `Spectre.GAM.Projection` and `Spectre.GAM.Value`
facades. [Activity lifecycle](ACTIVITY_MOUNTS.md#lifecycle-and-recovery) ·
[Storage configuration](DOMAIN_STORAGE.md).

### Opening existing data

Stop the previous writer and try the upgrade against a copy. A compatible
Root checkpoint still goes through the normal application fingerprint check.
A reviewed `checkpoint_migrator:` handles compatible application changes.
GAM historical reads and resuming a pending operation are separate operations.

| Data encountered | Result in 0.5.0 |
| --- | --- |
| A current mount checkpoint exists | Spectre loads the current key first and checks the checkpoint normally. |
| Only the 0.4.1 checkpoint exists for that mount | Startup reports `:incompatible_0_4_1_mount_checkpoint` and preserves the saved data. |
| Recovery encounters an incompatible mounted GAM journal entry | `:incompatible_0_4_1_mount_journal` |
| Execution encounters an incompatible frozen mount context | `:incompatible_0_4_1_mount_execution` |

For an incompatible mount, keep the original store and dependency lock. Use the
0.4.1 pin above to continue running that application. Start a fresh 0.5.0 session
under a new storage identity. Reading canonical history alone
never authorizes repeating an effect. [Root checkpoint migration](#upgrade-a-durable-checkpoint).

## Port a legacy application

For projects moving from 0.3, Spectre separates the Stack, Agent and Server. GAM governs the
consequences declared by the host. The following steps cover route recognition,
conversation ownership, asynchronous work and stores. [Automatic GAM](MANAGED_GAM.md).

## What changes

| 0.3 application pattern | 0.5.0 AgentServer pattern |
| --- | --- |
| Agent DSL mixes route selection and route-body execution | Agent declares routes; Server implements `handle_flow({flow, intent}, input, ctx)` |
| `Instance` owns the legacy conversational lifecycle | `Spectre.Server.Runtime` owns Server context, workers, continuations and pending intentions |
| Application orchestrates `turn` / `execute` | Return command-bearing contexts; the Server acquires commands and delivers results |
| `act`, `reason`, `reply` inside routing blocks | Ordinary Server callbacks using `generate`, `respond`, `propose` and installed helpers |
| Policy DSL around protected actions | Automatic GAM, registered effects, `handle_action` business checks and `handle_pending` conversation |
| `learn: true` | `collect_intent: true`: explicitly collect intent examples |
| `embedding:` examples on a rule | `semantic_examples:` describes the intent examples more clearly |
| `via:` routing pipeline and `:classifier` / `:semantic_cache` names | `strategies:` with `:local_classifier` / `:intent_dataset`; older spellings remain aliases |
| Direct package or legacy planner integration | Declare scoped tools with `Spectre.Integration`. Use package descriptor helpers where the package supplies them. |
| Instance checkpoint/Run continuation | Server checkpoint + command outbox and GAM journal; no automatic format conversion |

The current source removes the Instance and Run execution APIs. Port each caller before updating its Spectre dependency. Keep legacy checkpoints with the release that wrote them until the application has migrated its data.

## What remains

Stack installation, custom models/classifiers, regex, embedding similarity,
local and LLM classifiers, custom router adapters, fallbacks, intent examples,
training and evaluation are retained. The classifier does not need to be the
response model. Online example collection is still useful even before a text
has an embedding: the dataset holds labelled text; vector indexes contain only
valid compatible vectors. `collect_intent` does not automatically retrain or
make a protected route safe to learn. See [Training](TRAINING.md).

Streaming remains available, with provisional previews separated from final
consolidated results. Standalone satellite APIs remain available too; their
existence does not make arbitrary direct calls governed or durable.

## 1. Split the application modules

For this model-free example, the Agent binds the Server directly. Add
`stack:` once the application installs a package or declares a reusable
Activity. The `server:` binding names the callback module. The Agent
can appear first in a single-file example.

```elixir
defmodule MyApp.SupportAgent do
  use Spectre.Agent, server: MyApp.SupportServer

  router strategies: [:regex]

  flow :support do
    on :pricing, regex: ~r/^pricing$/i
  end
end

defmodule MyApp.SupportServer do
  use Spectre.Server

  @impl true
  def handle_flow({:support, :pricing}, _input, ctx),
    do: respond(ctx, "Plans start at EUR 20.")

  def handle_flow(:unmatched, _input, ctx),
    do: respond(ctx, "Do you mean pricing or account deletion?")
end
```

Add the full recognition pipeline only after connecting its adapters. Put
unmatched/ambiguous handling in `handle_flow(:unmatched, ...)`, examining
`ctx.routing.reason`. Use `classify` for a classification command or `generate`
with an application `:understand` prompt when richer model reasoning is needed.
Do not invent a new route outside the declared Agent catalog from model text.

## 2. Move continuations and OTP work to the Server

`generate(ctx, prompt, on_result: tag)` returns a context; the successful callback
is `handle_result(tag, {:generated, response}, ctx)`. Use `respond` for output.
Use `propose` for a bound governed operation. Result tags are application names,
not implicit new route declarations.

Native `handle_call`, `handle_cast`, `handle_info` and other OTP callbacks are
supported in the same owner. Keep their normal tuple return shape with `ctx` as
state. Framework messages are handled before application catch-alls. Use
`assigns` for portable application state and `private` for volatile handles.
Slow work belongs in workers, not a blocking callback.

`await_input` owns a foreground user reply. `await_reply` waits for an actor in
the background. Neither should be confused with an active GAM consent. See
[Agent and Server](AGENT_SERVER.md) for exact helper contracts.

## 3. Reconnect consequences through GAM

The earlier 0.4 preview used `authority: :development` or a manually constructed
`gam: {module, config}`. Both are replaced by automatic AgentServer integration.
`identity` is now closed to `subject`, `conversation`, `task`, `tenant`, `org` and
`organization`. Remove extra business/credential fields; use `subject` for the
represented account and application state for other business data. Conflicting
atom/string aliases fail startup.

Remove the authority selector and replace the tuple with operation/storage options;
remove application Host, Scope and ingress construction. Existing persisted
preview authority histories are not silently rewritten or assigned new authority.
Keep the old record and handle any pending work before starting a new configuration.


Inventory the effects your application governs. Register their adapters and
configure allowed operation names in `gam: [operations: ...]`, with `confirm: true`
where consent is required. Pass the authenticated identity and configure storage.
AgentServer builds the Domain, Scope, records and standard consent protocol;
there is no application Host or environment-specific integration.

Move business checks into `handle_action/2` and conversation into `handle_pending/3`.
A route's `protected: true` cannot grant permission. A model-generated action and a
deterministic route reach the same admission path. Preserve proposal metadata
from Kinetic so catalog/schema validation remains meaningful. Installing a
classifier/tool does not authorize the consequences it suggests. See
[Automatic GAM](MANAGED_GAM.md) for the configurable and fixed responsibilities.

Replace “request accepted, therefore done” handling with observed results:
`{:governed, %{outcome: %{status: :succeeded}}}` means observed success;
`{:governed_unknown, details}` requires reconciliation. Refusal and uncertainty
must not become unbounded retries.

## 4. Register and call installed tools

For a scoped tool, install the package in `MyApp.AI`, set `stack: MyApp.AI`
on the Agent and use `call_tool(ctx, {installation, operation}, args, opts)`.
The installation ID and operation name select the adapter. The `on_result:`
option supplies the tag for the continuation.
If a package declares a generated helper such as `kinetic`, `mnemonic`
or `lens`, set `use Spectre.Server, tools: MyApp.AI` to generate that
private function in the callback module. [Declare your own tools](CUSTOM_STACK_TOOLS.md).

The Stack descriptor selects the adapter and resource contracts. The runtime
resolves named resources and normalizes governed operations to proposals before
persistence. Your context is not a package client struct. Set `stack_runtime:`
to the supervised runtime name when installed operations require resources.

For explicit model AL interpretation, call `kinetic(ctx, response, ...)` from
`handle_result` after generation. Alternatively use `planning: true` and its
planner continuation; do not run both paths for the same response. See
[Stack tools](STACK_TOOLS.md) and each companion package's migration guide.

## 5. Migrate consent and recovery deliberately

Move conversational confirmation decisions into `handle_pending`. A topic
change can suspend a pending intention, route the new input, and schedule
closure. Enable authenticated GAM lifecycle observations and durable checkpoints
before using durable closure helpers. Reopening an intention requires a fresh
presentation; a restored old “yes” is not fresh consent.

Do not load an Instance checkpoint into a Server store. There is no general
converter that can infer missing authority, presentations or external outcomes.
Choose a host-owned migration boundary, preserve old audit/history, reconcile
in-flight external effects, and start the Server with deliberately translated
application state. Never translate an old pending policy into approved GAM
Evidence simply because the UI once showed a confirmation.

Server snapshots pin application and tool compatibility fingerprints. Changing
an installed package's Spectre requirement changes its binding identity, even
if its implementation stays the same. After an explicit checkpoint migration,
safe cognitive requests against a changed binding complete with
`:tool_contract_changed`. Governed and nonrepeatable work with an uncertain
outcome stays subject to reconciliation. Keep the original fingerprints and see
the companion branch's ServerStore documentation for Ledger recovery.

Custom databases can now implement the single `Spectre.Server.Store` behaviour
with `ledger_*` and optional `projection_*` groups, selected through
`gam: [storage: {MyStorage, reference}]`. Existing GAM storage adapters remain
supported; see [Domain storage](DOMAIN_STORAGE.md#custom-storage).
Use `Spectre.Server.reset/2` for a fresh application/GAM session on the current
backend, preserving old audit history. Unlike storage recovery, reset reruns
initialization from startup defaults. Keep the originating session token with
external work and return it through `deliver/5`; after reset, arbitrary callback
tags require `session:`. See [session reset](AGENT_SERVER.md#resetting-an-agent-session).

## 6. Verify the application, not just compilation

Exercise matched, ambiguous, unmatched and provider-failure paths. Check separate
classifier/generation models, text-only dataset collection and vector admission,
stream consolidation, every installed helper, consent rejection/topic change/
expiry, and restart during an external operation. Assert that effects are not
repeated and that reported success comes from actual Outcomes.

The [nine-package integration](https://github.com/elchemista/spectre_ecosystem/blob/main/integration/stack_tools/README.md) provides a
runnable reference with fake external transports and real package/GAM/persistence
contracts. It complements your application's tests; it does not validate live
credentials or the host's production authorization policy.

The [old tutorial](https://github.com/elchemista/spectre/blob/0.4.0/docs/legacy/GETTING_STARTED_0_3.md) and
[old architecture](https://github.com/elchemista/spectre/blob/0.4.0/docs/legacy/ARCHITECTURE_0_3.md) remain available for comparison.

## Mounted Activities

Add `server:` to reusable Activity declarations and move route bodies into that
Server's `handle_flow` callbacks. Mount with `governed:` operation references
(or existing logical `bind:` targets). Configure the root AgentServer's allowed
GAM operations once; Spectre automatically passes its existing Domain and
execution boundary to every Activity and records invocation provenance. Do not
create another Domain, copy the authority ledger or extend ingress manually.

Each child has its own GenServer, assigns, workers, streams, pending intentions
and checkpoint key. They can work concurrently under the same GAM laws. Address
text replies with `activity_mount:`; UI decisions use the originating mount and exact
presentation through `Server.decide/4`. Approval in one Activity does not authorize
another. Timers record lifecycle changes in the shared ledger without erasing
Duties. Legacy Instance Activity snapshots are not automatically converted. See
[the full Activity example and ownership table](ACTIVITY_MOUNTS.md).

## Upgrade a durable checkpoint

A compatible Root checkpoint can still carry a different definition fingerprint
after recompilation. For durable deployments,
drain work, back up and rehearse recovery against a copy of the old store.

1. Preserve the Agent identity, storage namespace, authority configuration and
   any application-owned payloads needed to resolve saved work.
2. If the definition fingerprint changed, configure the verified application
   callback as `checkpoint_migrator: {MyApp.CheckpointMigration, :migrate}`
   on Server startup. It receives the old projection and metadata with
   `agent`, `server`, `schema_version`, `from` and `to`. Verify the
   expected source and target fingerprints and return `{:ok, projection}`
   or `{:error, reason}`. A migrated route can also return the dispatch-key
   mapping in the third element of the success tuple.
3. Preserve the recorded continuation identity and reconcile already admitted
   effects through GAM. Confirm that a saved effect is observed once and
   recovered consent uses its valid Presentation before reconnecting users.

For a reviewed upgrade whose saved application data already matches the
new code, the migration callback can return the projection as received.
Configure `:reviewed_checkpoint_upgrade` with the exact `{from, to}`
fingerprints recorded during the rehearsal.

```elixir
defmodule MyApp.CheckpointMigration do
  def migrate(saved, %{from: from, to: to}) do
    case Application.fetch_env!(:my_app, :reviewed_checkpoint_upgrade) do
      {^from, ^to} -> {:ok, saved}
      _ -> {:error, :unreviewed_checkpoint_upgrade}
    end
  end
end
```

The 0.4.0 checkpoint regression verifies that a safely replayable acquired
command uses its original command ID after migration. Rejected migration
leaves the saved checkpoint intact. An ephemeral Agent starts a fresh session
without a stored checkpoint upgrade.
[Checkpoint and route migration](AGENT_SERVER.md#checkpoints-and-reconciliation).

Reuse your existing installed helpers, or adopt `Spectre.Integration` for
new services, tools, Flow Ports and Activity types. Add a callback using
`start_activity/4` when an independent job should run alongside chat.
Governed proposals from new Activities use the same Domain.
[Stack integration](STACK.md#typed-package-integrations),
[Activity lifecycle](AGENT_SERVER.md#run-a-background-activity).

## Recognition precedence in the new Server

`Spectre.Server.Router` treats an explicit regex match as hard evidence by
default. This prevents an approximate cache/classifier hit from replacing a
command such as “mappa memoria”. Route `strength:`/`regex_strength:` declarations
can explicitly weaken a rule; `router regex_strength: :weak` keeps the old
normal-rule precedence for the Server.
