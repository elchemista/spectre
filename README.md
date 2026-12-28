# Spectre

[![Hex package version](https://img.shields.io/hexpm/v/spectre)](https://hex.pm/packages/spectre)
[![Documentation for 0.5.4](https://img.shields.io/badge/docs-0.5.4-2563eb)](docs/START_HERE.md)
[![CI on main](https://github.com/elchemista/spectre/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/elchemista/spectre/actions/workflows/ci.yml?query=branch%3Amain)
[![Elixir requirement](https://img.shields.io/badge/Elixir-~%3E%201.19-4B275F)](docs/INSTALLATION.md)
[![Apache 2.0 license](https://img.shields.io/badge/license-Apache%202.0-blue)](LICENSE)

Spectre is an architecture and ecosystem of Elixir libraries for building and
operating **enterprise AI agents**. It is designed for teams that give agents
access to business systems and need to control what those agents can do,
recover interrupted work, and account for the actions they take.

Prompts guide the model. Application code defines the workflow, and the OTP
runtime supervises its execution. When an agent proposes a governed operation,
the **Governed Act Model (GAM)** checks the agent's authority and records the act
before an adapter may execute it. With durable storage, the team can restore a
checkpoint after a restart, inspect the outcome of a completed operation, and
reconcile an attempt whose result is still unknown.

An application assembles its libraries in a **Stack**. Prism selects models,
Directive turns goals into executable missions, and Ledger persists checkpoints
and governance history. The core defines the contracts these libraries use to
select a model, start an Activity or store an event. Your own libraries can
implement those contracts or register new tools. A deterministic rule and a
model can initiate the same workflow, and the same authority checks apply to
its effects.
[Ecosystem libraries](#satellite-libraries) · [Integrate your own library](#extend-spectre-with-your-own-library).

In the website-to-email demo, Directive runs a mission as a supervised
**Activity**. The mission uses Lens to find a contact and prepares a draft.
Saving the draft and sending the email are two separate operations, each with
its own approval. While the mission waits, the **AgentServer** can handle
another request. Each Activity has its own state and execution reference, so
the Server can signal, revise or stop one mission while the others continue.
[Follow the mission from request to delivery](docs/DEMO.md#chat-and-native-website-missions).

## What is GAM?

GAM separates three questions a production system needs to answer. Who gave
the agent authority to act? Which operation did that authority cover? What
actually happened when it ran?

For the email above, the application registers the send operation and requires
human consent. The reviewer sees the exact recipient and message. GAM checks
that consent against the proposal and the agent's **Mandate**, then records an
**Act** before the mail adapter may send. An **Outcome** records what the
adapter observed. If the connection drops during delivery, the application can
use the Act and its attempt history to reconcile that send before trying again.
[GAM in Spectre](docs/GAM.md) · [GAM manifesto](https://spectre.guide/en/governed-act-model).

## Stack → Agent → Server

![Spectre: From conversation to governed work](docs/assets/readme-architecture.svg)

[Diagram source](docs/assets/readme-architecture.mmd).

- **Stack** installs models, tools, reusable flows and Activity types. Omit the
  Stack when the Agent only uses application callbacks or a directly configured
  model.
- **Agent** declares which routes the router can choose and which Stack flows
  are visible. A route names the handler that will receive the message.
- **Server** owns the conversation. Callbacks return a Context with state
  changes and commands. Workers run model and tool calls. A process-backed Activity can start with the Agent or on demand.
  Each execution uses the Root's GAM Domain.

| What you want to change | What you implement | Example |
| --- | --- | --- |
| How the agent recognizes a request | Configure local rules, embeddings or classifiers in the Agent. A Router Adapter can contribute scores from your own Elixir code. | [Extend routing with a small decision graph](docs/ROUTING.md#implement-a-decision-graph-in-your-application) |
| When the agent can change context | Set an entry policy for the Agent, a flow or one route. | [Ask before opening a refund form](#control-entry-to-routes-and-topics) |
| How it answers | Return a fixed reply or ask a configured model to generate one. Both use the same Server callback. | [Local rules and model-backed chat](docs/EXAMPLES.md#chat-and-reusable-documents-flow) |
| What can run concurrently | Start Activities with independent state and execution references. The Root can receive their messages, signal one and cancel another. | [Run two parcel cases](docs/EXAMPLES.md#two-parcel-cases-in-one-conversation) |
| Which capabilities other agents can reuse | Package a tool, a Flow or an Activity type and install it in a Stack. | [Wrap an existing invoice client](docs/CUSTOM_STACK_TOOLS.md) |
| What survives a restart and who can act | Choose a coordination store, register governed effects and configure consent. A recorded admission and an observed result answer different questions. | [Storage and recovery](docs/DOMAIN_STORAGE.md) · [Human approval from a second agent](docs/EXTERNAL_APPROVALS.md) |

## Install

Requires Elixir `~> 1.19`.

```elixir
{:spectre, "~> 0.5.4"}
```

Run `mix deps.get` and commit `mix.lock`. Spectre installs ExGAM `~> 0.1.2`
automatically. [Installation](docs/INSTALLATION.md#upgrading-gam-to-exgam)
explains how to update an application that still locks ExGAM 0.1.1.

**Upgrading an existing store? Back up the whole Domain first.** After its first
write, 0.5.4 stores local coordination data in a format that 0.5.2 cannot read.
[Backup and rollback](docs/COMPATIBILITY.md#moving-from-052).

**Upgrading from 0.5.0?** Existing tasks need no new settings. Review
[checkpoint compatibility](docs/COMPATIBILITY.md#upgrading-existing-stores)
before deploying to a persistent store.

Mounted and on-demand work share the Activity API. Check the migration guide
before opening a 0.4.1 store.
[Upgrade from 0.4.1](docs/MIGRATING_TO_0_4.md#upgrade-an-existing-agentserver).

## Build a deterministic agent

This Agent recognizes pricing questions using local rules. The Server replies
with application text. No model configuration is needed.

```elixir
defmodule MyApp.SupportAgent do
  use Spectre.Agent, server: MyApp.SupportServer
  router strategies: [:regex, :bag, :jaro]

  flow :support do
    on(:pricing,
      regex: ~r/\b(price|pricing|cost)\b/i,
      bag: ["subscription plans"],
      jaro: ["monthly subscription"]
    )
  end
end

defmodule MyApp.SupportServer do
  use Spectre.Server

  def handle_flow({:support, :pricing}, _input, ctx),
    do: respond(ctx, "Plans start at EUR 20 per month.")

  def handle_flow(:unmatched, _input, ctx),
    do: respond(ctx, "Ask me about pricing.")
end

{:ok, server} = Spectre.Server.start_link(agent: MyApp.SupportAgent, consumer: self())
{:ok, interaction} = Spectre.Server.input(server, "What is the price?")

receive do
  {Spectre.Server, ^server, {:response, ^interaction, text, _metadata}} ->
    IO.puts(text)
after
  5_000 -> raise "No response from the agent"
end
```

`:support` is the flow and `:pricing` is the route inside it. Together they
form the key in `handle_flow/3`. The router tries a pattern or compares the
message against the `bag:` and `jaro:` examples. An unrecognized message
reaches `:unmatched`. The second callback argument is a normalized
`%Spectre.Input{}`. This handler ignores it because the response is fixed.
The third is the current Context. Return it through `respond/2`.

`server:` binds the Agent to its callback module. At startup `agent:` chooses
the Agent and `consumer: self()` sends events to this caller. `input/2`
acknowledges intake with an interaction ID. Match that ID in the asynchronous
`:response` event. `text` is the reply and `_metadata` is its optional
response metadata. The five-second receive timeout belongs to the caller.
The same example is available with `mix run docs/examples/agent_server_quickstart.exs`.

In an application, supervise the Server or use `Spectre.summon/1`
for per-subject ownership. [Getting started](docs/GETTING_STARTED.md).

## Trace a message through the runtime

Run `mix run docs/examples/parcel_support.exs` from this checkout. It uses a
few local rules and ordinary Elixir processes. No account or model key is needed.

1. The Agent exposes two case routes. An application-defined adapter walks a small
   decision graph and scores a visible route for “My parcel arrived damaged”.
2. The Server receives `handle_flow({:support, :damage_case}, input, ctx)` and
   starts a case Activity. The Activity stores its issue and calls
   `message_parent/2`. The Root consumer receives the opening event with that case's ref.
3. “My parcel is late” opens another case. The Root answers `status` while
   both are live. A signal carrying a photo finding completes the first case.
   Cancelling the second produces a separate terminal event.

The decision graph and its traversal are ordinary Elixir written by the
application. The example uses
the public Adapter behaviour for that one decision. The same Server and
Activity also work if a regex or a classifier selects either case route.
[Graph implementation](docs/ROUTING.md#implement-a-decision-graph-in-your-application) ·
[Example and expected output](docs/EXAMPLES.md#two-parcel-cases-in-one-conversation).

## Add model-backed chat to the same agent

Keep the pricing route and its fixed reply. Configure a model in the Agent and
change the Server's unmatched clause to request generation. The classifier
that selects a route and the model that writes an answer can be configured
independently.

```elixir
# In the Agent
model(MyApp.ChatModel)

# In the Server, alongside the existing pricing handler
def handle_flow(:unmatched, _input, ctx), do: generate(ctx, :chat)
```

Supply a `:chat` prompt and a module implementing `Spectre.LLM`. A worker calls
the model. The default result handler sends the generated reply to the consumer.
Run `mix run docs/examples/core_agents/run.exs` to try this with a local
provider fixture. The same script adds a Documents Flow whose lookup uses a
tool and otherwise falls back to chat. [Modules and prompt](docs/EXAMPLES.md#chat-and-reusable-documents-flow).

## Control entry to routes and topics

An agent can answer pricing questions freely, check booking access through
GAM and ask the user before opening a refund form. Try all three from this
checkout with `mix run docs/examples/entry_policies.exs`. The demo prints the
route tree and asks you to type `yes` or `no`. It never issues a refund.

Set the default in the Agent. Each flow inherits its parent’s policy, and a
single route can override it.

```elixir
entry_policy :free

flow :booking, entry_policy: :governed do
  on :availability, regex: ~r/^availability$/
  on :cancellation, regex: ~r/^cancel booking$/, entry_policy: :confirm
end

flow :payments, entry_policy: :confirm do
  on :refund, regex: ~r/^refund$/
end
```

| Policy | Before the handler runs or the topic changes |
| --- | --- |
| `:free` (default) | The usual routing and navigation checks apply. |
| `:governed` | GAM must authorize entry. |
| `:confirm` | GAM also waits for the user's approval through your application's consumer. |

Run `mix spectre.routes MyApp.Agent --tree` with your Agent module to see the
effective policy on every branch. Entry approval covers one selection.
A subsequent operation such as sending money still needs its own authority.
[Full example and route tree](docs/ROUTING.md#entry-policies) ·
[Consumer and terminal demo](docs/EXAMPLES.md#approve-or-reject-route-entry) ·
[Upgrading a persistent Domain](docs/COMPATIBILITY.md#moving-from-053).

## Conversational flow navigation

A single Server can switch from booking to pet policies and resume the
booking with the same passenger count. Declare destinations with `navigation:`
on each eligible flow. The response model can request a move, and your Server
decides whether to call `navigate/3`. Spectre checks the destination against
the current input, applies the destination flow's entry policy and allows
one attempt per turn.

Run `mix run docs/examples/navigation/run.exs` to try the booking example with
its own JSON decoder. It runs without a classifier or Kinetic. The
[navigation guide](docs/ROUTING.md#conversational-flow-navigation) covers
topic prompts, suspended flows and recovery.

## Open chat with Directive missions

A user can set a goal in chat and refine it over several turns. The optional
Directive package interprets ordinary Root input through `Spectre.Activity.Chat`.
This is the install line in the demo's Stack. Its model is a deterministic
fixture so you can try the conversation locally.

```elixir
install(Spectre.Directive, allow_new_plans: true, chat: [model: DemoSpectre.ChatMission])
```

For an agent that follows developer-authored plans, set `allow_new_plans: false` and
start a mission with `steps:` in its Activity arguments. The model cannot add or
replace steps. Chat can still inspect or stop a mission.

| User message in the demo | What happens |
| --- | --- |
| `Nuova missione: confronta i fornitori e poi prepara una sintesi` | Directive starts an Activity with that goal and composes the plan inside it. |
| `Mostra il piano` | The running mission reports its status through its execution ref. When several missions match, the user can specify the ref. |
| `Modifica la missione: includi i tempi di consegna` | A revision targets the chosen execution. Its previous question expires. |
| `Ferma la missione` | The Root requests cancellation. An already admitted effect keeps its GAM identity for reconciliation. |
| `Riprova REF` | For a failed, restartable mission, use its actual ref. A fresh execution records which failure it retries. |

An ordinary turn can pass through to the Agent's router. A reply to a mission's
question can target its ref and wait revision. The mission can only call tools
within its configured scope, and governed effects still use the Root's Domain.
The same lifecycle is available to an Activity written entirely in Elixir.
[Demo walkthrough](docs/DEMO.md#compose-and-control-a-mission-in-chat) ·
[Build an Activity in Elixir](docs/AGENT_SERVER.md#run-a-background-activity).

## Routing strategies

The Agent's router can combine several ways to recognize an intent. Choose the
strategies that suit your application:

| Strategy | Recognizes input using | Requires |
| --- | --- | --- |
| `:regex` | Explicit text patterns. | Route `regex:` patterns. |
| `:bag` | Character similarity to example phrases. | Route `bag:` examples. |
| `:jaro` | Spelling similarity to example phrases. | Route `jaro:` examples. |
| `:intent_dataset` | Reviewed exact examples and optional vector search. | Intent examples; an embedder for vector lookup. |
| `:embedding` | Meaning similarity to route examples. | An embedding adapter and `semantic_examples:`. |
| `:local_classifier` | A local intent classifier's prediction. | A configured local classifier. |
| `:llm_classifier` | A language model's choice among declared intents. | A configured intent model. |

Combine deterministic routes with embedding and LLM fallback. Supply your
embedding adapter and classifier model in the Agent.

```elixir
# Inside an Agent with regex and semantic_examples on its routes.
embedding MyApp.Embeddings
classifier :llm, MyApp.IntentModel

router strategies: [:regex, :embedding, :llm_classifier]
```

Regex recognizes explicit shortcuts. Embeddings compare vector similarity
against route examples. Strong local evidence can select a route before the
classifier is needed. [Router options and fallbacks](docs/ROUTING.md).

## Extend Spectre with your own library

For an existing document client, declare the integration once in the package.
The client in this example is your application's `MyApp.DocumentClient`.

```elixir
defmodule MyApp.Documents do
  use Spectre.Stack.Installable, id: :documents, version: "1.0.0"

  @impl true
  def integration(_config) do
    Spectre.Integration.new()
    |> Spectre.Integration.tool(:read, __MODULE__, args: [id: :string])
  end

  def prepare(:read, %{id: id}, _binding) when is_binary(id), do: {:ok, id}
  def prepare(:read, %{"id" => id}, binding), do: prepare(:read, %{id: id}, binding)
  def prepare(:read, _payload, _binding), do: {:error, :invalid_document_id}
  def invoke(:read, id, _environment), do: MyApp.DocumentClient.fetch(id)
  def project(:read, result), do: {:ok, result}
end
```

The package ID is the default local name. `version:` identifies the library
release in the installable manifest. `install MyApp.Documents` adds it to the
Stack. `integration/1` receives the compiled installation configuration.
`:read` names the operation, `__MODULE__` supplies its adapter and `args:`
describes the public argument schema. `prepare/3` validates and normalizes the
actual request. A worker calls `invoke/3` with the normalized value and
`project/2` returns the portable value delivered to the continuation.
`MyApp.DocumentClient.fetch/1` accepts the normalized document ID and returns
`{:ok, document}` or `{:error, reason}`. The projection preserves that tuple.
The binding and environment arguments carry runtime context for adapters that
use named resources or need the authenticated subject.

From a Server callback, call
`call_tool(ctx, {:documents, :read}, %{id: "D12"}, on_result: :loaded)`.
In `handle_result(:loaded, result, ctx)`, `result` is the value projected by
the adapter. A local helper such as `kinetic/3` is available when the package
declares it and the Server uses `tools: MyApp.Stack`. Both paths use the same
resolved operation binding.

The same `integration/1` can register `service/4` for a behaviour, `flow/3`
for routes an Agent may expose, and `activity/4` for on-demand background
work. For a consequential operation, `governed:` connects the tool to a
registered GAM effect and the application sets its policy.
[Complete invoice-client example](docs/CUSTOM_STACK_TOOLS.md).
[Package contracts and options](docs/STACK.md#typed-package-integrations).

## Satellite libraries

All nine libraries are optional. Install only the capabilities your Stack needs.

| Library | Purpose |
| --- | --- |
| [spectre_beam](https://github.com/elchemista/spectre_beam) | Receive and deliver messages through external channels. |
| [spectre_directive](https://github.com/elchemista/spectre_directive) | Manage resumable missions, plans and their next steps. |
| [spectre_kinetic](https://github.com/elchemista/spectre_kinetic) | Turn model output into validated action proposals. |
| [spectre_lab](https://github.com/elchemista/spectre_lab) | Inspect agents and checkpoints; test and compare recorded runs. |
| [spectre_ledger](https://github.com/elchemista/spectre_ledger) | Persist Server state and GAM history, with file and PostgreSQL storage. |
| [spectre_lens](https://github.com/elchemista/spectre_lens) | Browse websites, inspect pages and perform browser actions. |
| [spectre_mnemonic](https://github.com/elchemista/spectre_mnemonic) | Store, search and recall agent memory. |
| [spectre_prism](https://github.com/elchemista/spectre_prism) | Select models for generation, classification and embeddings. |
| [spectre_pulse](https://github.com/elchemista/spectre_pulse) | Exchange authenticated messages between agents across transports. |

Related tools: [spectre_ecosystem](https://github.com/elchemista/spectre_ecosystem)
runs compatibility checks across packages;
[spectre_studio](https://github.com/elchemista/spectre_studio) provides a LiveView
control panel for deployments pinned to the earlier Instance runtime.

## From conversation to governed work

Server helpers return commands in the Context. `on_result:` names the callback
continuation. Models, classifiers and tools run in workers; native OTP callbacks
remain available in the same conversation owner.

Configure permitted effects through `gam: [operations: ...]`. Confirmation,
when required, binds the human's decision to the exact presented operation.
Installing a tool or receiving a model proposal does not grant authority.
Mounted Activity servers have independent state and workers while sharing their
root AgentServer's GAM Domain and the mount's restrictions.

RAM-only operation is supported. Ledger can persist canonical GAM history,
Server coordination and the Domain's historical projection in the application's
PostgreSQL database. Application payload callbacks choose where content is stored
and how it is protected.

`Spectre.Server.reset(server)` starts a fresh session, including mounted Activities,
while keeping the root PID. Use `storage: :ephemeral` to explicitly reset into RAM.
See [Server lifecycle](docs/AGENT_SERVER.md#resetting-an-agent-session) and
[custom storage](docs/DOMAIN_STORAGE.md) for reset semantics and the single
`Spectre.Server.Store` behaviour.

Your application defines the business rules in `handle_action/2`. Tasks run
without a budget by default. For operations that need replay protection,
[Managed GAM](docs/MANAGED_GAM.md#let-the-application-define-its-operations)
can use an application request ID. The root consumer can inspect the resulting
command with `Spectre.GAM.status/2` and check an uncertain outcome with
`Spectre.GAM.recover/2`.

## Example: ask before sending an email

After registering the email effect, configure the operation on the root:

```elixir
# Options for Spectre.Server.start_link/1; the application authenticates the user.
identity: %{subject: user.id},
consumer: chat_process,
gam: [operations: %{{:kinetic, :send_email} => [confirm: true]}]
```

The business callback proposes the concrete draft instead of sending it directly:

```elixir
def handle_flow({:mail, :send}, _input, ctx) do
  propose(ctx, {:kinetic, :send_email},
    %{"to" => ctx.assigns.recipient, "body" => ctx.assigns.draft},
    on_result: :sent)
end

def handle_result(:sent, {:governed, %{outcome: %{status: :succeeded}}}, ctx),
  do: respond(ctx, "The mail service confirmed the send operation.")
```

These are application fragments: the effect registration, draft preparation and
chat consumer are supplied by the host. The consumer displays the exact draft,
acknowledges rendering and submits the human's separate confirm/reject decision.
GAM checks that decision before execution. [Managed GAM](docs/MANAGED_GAM.md)
shows those calls. [The website-to-email example](docs/EXAMPLES.md#browse-remember-prepare-email-and-ask-permission-to-save)
connects website inspection, drafting, refusal and failure handling.

## Guides

| Goal | Start here |
| --- | --- |
| Add your own tool or cloud API | [Stack and invoice SDK walkthrough](docs/CUSTOM_STACK_TOOLS.md) |
| Follow input, approval and result end to end | [Step-by-step walkthrough](docs/HANDLER_WALKTHROUGH.md), [Callback order and return types](docs/SERVER_CALLBACKS.md) |
| Build and run an agent | [Getting started](docs/GETTING_STARTED.md) |
| Choose recognition strategies | [Routing](docs/ROUTING.md), [Training](docs/TRAINING.md) |
| Implement custom adapters and behaviours | [Behaviours and adapters](docs/BEHAVIOURS.md) |
| Understand processes, Context and continuations | [Architecture](docs/ARCHITECTURE.md), [Server](docs/AGENT_SERVER.md) |
| Add models, browser, memory and other packages | [Stack tools](docs/STACK_TOOLS.md) |
| Require local or external human consent | [Managed GAM](docs/MANAGED_GAM.md), [external approval](docs/EXTERNAL_APPROVALS.md) |
| Configure persistence and content storage | [Domain storage](docs/DOMAIN_STORAGE.md), [payload storage](docs/PAYLOAD_STORAGE.md) |
| Run parallel reusable capabilities | [mounted Activities](docs/ACTIVITY_MOUNTS.md) |
| Run a complete website-to-email workflow | [Examples](docs/EXAMPLES.md), [LiveView demo](docs/DEMO.md) |
| Generate an agent or package, inspect routes or run Doctor | [Mix tasks](docs/START_HERE.md#mix-tasks) |
| Measure memory, mailbox growth and Root responsiveness | [Reproduce the OTP profiles](docs/OTP_PROFILE_0_4.md) |
| Deploy, test or migrate | [Production](docs/PRODUCTION.md), [Testing](docs/TESTING.md), [Migration](docs/MIGRATING_TO_0_4.md) |

The [documentation index](docs/START_HERE.md) links the full 0.5.4 reference.
Applications moving from Instance or Run should follow the [migration guide](docs/COMPATIBILITY.md).

[Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Changelog](CHANGELOG.md) ·
[Application authoring reference](LLMS.md)
