# Routing

Routing recognizes input and selects a declared handler. The Agent chooses
possible intents and evidence. The Server chooses whether to reply, generate
text, call a tool or start an Activity. A route never grants execution authority.

| What the user wants | What handles it |
| --- | --- |
| A known command such as “prices” | A declared route and its `handle_flow/3` clause. The reply can be a literal string. |
| Open chat | `handle_flow(:unmatched, input, ctx)` can call `generate/2`. A model answers through the normal result callback. |
| A mission inside chat | Route the intent by a declared label, or make a bounded classification from the current callback. Host code decides whether to call `start_activity/4`. |
| A reply to a mission's question | The host targets the Activity and exact pending reference, or the runtime matches an eligible wait. [Reusable flows and replies](AGENT_SERVER.md#reusable-flows-and-targeted-answers). |

An Agent that only handles open chat can omit declared routes and a Stack.
It needs a Server, a response provider and a chat prompt. [Runnable examples](EXAMPLES.md).

## Combine regex, semantic matching and a classifier

Use explicit patterns for known commands, embeddings for similar meanings, and
an LLM classifier when earlier evidence cannot select a route:

```elixir
defmodule MyApp.SupportAgent do
  use Spectre.Agent, stack: MyApp.AI, server: MyApp.SupportServer

  embedding MyApp.Embeddings
  classifier :llm, MyApp.IntentModel

  router strategies: [:regex, :embedding, :llm_classifier]

  flow :support do
    on :pricing,
      regex: ~r/\b(price|pricing|cost)\b/i,
      semantic_examples: ["How much does a subscription cost?"]

    on :technical,
      semantic_examples: ["My API key stopped working"]
  end
end
```

`MyApp.Embeddings` and `MyApp.IntentModel` are adapters supplied by the host.
Supply `embed(text, opts)` returning numeric vectors and
`complete(prompt, opts)` returning a declared intent label as text, with the
models and credentials your application requires. See [provider contracts](#host-providers).
The Stack and Server are application modules as shown in [Getting started](GETTING_STARTED.md).

`"What is the price?"` selects `handle_flow({:support, :pricing}, input, ctx)`
through its regex. Other inputs can be recognized by similarity to the declared
examples or classified as `:pricing` or `:technical`. Regex collects the first
visible matching rule as hard evidence; the classifier is a fallback and does
not run on every turn.

`model MyApp.ChatModel` configures response generation separately. The
embedding adapter supplies vectors. Vettore provides vector indexes and
similarity search over compatible vectors. The classifier selects an eligible
declared route label. These roles can use separate providers and models.

## Choose evidence strategies

| Strategy | Route declaration | Prerequisites |
| --- | --- | --- |
| `:regex` | `regex: ~r/.../` | None. |
| `:bag` | `bag: ["subscription plans"]` | None. |
| `:jaro` | `jaro: ["monthly subscription"]` | None. |
| `:intent_dataset` | Declared labels; optional example and collection options. | Built-in labeled-example store, or a host dataset adapter. Exact lookup needs no encoder; vector lookup needs compatible stored vectors and a query encoder. |
| `:embedding` | `semantic_examples: ["How much does it cost?"]` | An embedding adapter. |
| `:local_classifier` | Declared labels. | A local classifier adapter, or trained artifacts for `Spectre.Classifier`. |
| `:llm_classifier` | Declared labels, optionally with examples. | A classifier model, or a compatible configured response model. |
| Native Router Adapter module | Data under its declared adapter id. | A module using `Spectre.Router.Adapter`. |

Choose the strategies your application needs. A host with all the adapters
configured can combine them:

```elixir
router strategies: [:regex, :intent_dataset, :bag, :jaro,
                     :embedding, :local_classifier, :llm_classifier]
```

`strategies:` expands to provider plugs in the listed order, followed by
arbitration and terminalization. `:llm_classifier` enables an arbitration
fallback; it does not make an unconditional model call at that position.
Generated pipelines also append dataset lookup when any route permits it
(the default). `semantic_cache?: false` disables that automatic lookup;
`dataset_lookup: false` excludes an individual route.

The retained aliases are `via:` for `strategies:`, `:semantic_cache` for
`:intent_dataset`, and `:classifier` for `:local_classifier`. Route options
`embedding:`, `via:` and `learn:` remain the older spellings of
`semantic_examples:`, `match_with:` and `collect_intent:`. Conflicting option
aliases raise errors. The legacy `:llm` step remains accepted but does not
enable LLM classification; use `:llm_classifier`. `:arbitrate` and
`:terminalize` are pipeline control steps, not evidence sources.

## Local string matching

Regex, bag distance and Jaro distance work without a model or an embedding
provider. This variant uses only local string matching:

```elixir
# Inside the Agent:
router strategies: [:regex, :bag, :jaro]

flow :support do
  on :pricing,
    regex: ~r/\b(price|pricing|cost)\b/i,
    bag: ["subscription plans"],
    jaro: ["monthly subscription"]
end
```

`"What is the price?"`, `"subscription plans"` and `"monthly subscription"`
all select the pricing route. The [executable quickstart](EXAMPLES.md#deterministic-quickstart)
supplies the Stack, Agent, Server and input loop for this variant.

Bag and Jaro compare input and examples after lowercasing, trimming and
collapsing whitespace. Bag uses `String.bag_distance/2` to compare character
multisets; Jaro uses `String.jaro_distance/2` for short, similar strings and
typos. Neither computes semantic meaning. Tune them against your own inputs.

## Add a labeled intent dataset

`Spectre.IntentDataset` stores labeled examples. Text-only examples support
exact recognition; vector lookup uses only valid compatible embeddings. It is
not a response cache. Start with exact lookup and no encoder:

```elixir
# Inside the Agent; uses the built-in dataset without a custom binding.
router strategies: [:regex, :intent_dataset], semantic_search?: false

flow :support do
  on :pricing,
    regex: ~r/^prices?$/i,
    semantic_examples: ["How much is a subscription?"],
    collect_intent: true
end
```

The built-in dataset includes static route examples from `semantic_examples:`,
`bag:` and `jaro:`, configured labeled offline sources, and reviewed online
examples. An exact hit makes no embedding call. Add and review an online example
explicitly with:

```elixir
{:ok, row} = Spectre.IntentDataset.put(
  "I need a custom subscription quotation",
  %{label: :pricing, strategy: :llm_classifier},
  agent: MyApp.SupportAgent)

{:ok, _verified} = Spectre.IntentDataset.verify(MyApp.SupportAgent, row.id)
```

`collect_intent: true` opts a route into eligible runtime collection; it does
not collect every recognized input or train a classifier. Online examples are
unverified by default and excluded from ordinary recognition until reviewed or
explicitly included. `dataset_lookup: false` excludes a route from dataset
recognition. The older `cache: false` has narrower custom-adapter behavior and
is not an equivalent replacement.

For a host store, bind `intent_dataset MyApp.Dataset, lookup: [exact: true,
semantic: false]`. Do not bind `Spectre.Router.SemanticCache` as its own adapter:
it is the dispatcher. See [Training](TRAINING.md) for offline sources, review,
snapshots, batch embedding and classifier training. Quantized Vettore search
can use Hamming distance with full-metric reranking; compatible embedding
profiles remain required.

## Add semantic matching

Use `:embedding` to compare the current text with route examples through a
host encoder:

```elixir
# Inside the Agent; MyApp.Embeddings must implement embed/2.
embedding MyApp.Embeddings, model: "your-encoder-model"

router strategies: [:regex, :embedding],
  embedding: [min_score: 0.85, min_margin: 0.05]

flow :support do
  on :pricing,
    regex: ~r/^prices?$/i,
    semantic_examples: ["How much does a subscription cost?"]

  on :technical,
    semantic_examples: ["My API key stopped working"]
end
```

The adapter receives query and example strings and returns numeric vectors.
Use the same compatible encoder for both. Example vectors are cached by
Agent/adapter/model identity; query encoding can still incur usage. Dataset
semantic lookup is a separate strategy over stored labeled vectors.

## Add a local classifier and an LLM fallback

Configure intent recognition independently from response generation. These
modules are host dependencies; the local adapter needs suitable trained
artifacts or its own classification implementation.

```elixir
# Inside the Agent; routes still need to be declared in its flows.
classifier :local, MyApp.LocalClassifier, artifact_dir: "priv/intents"
classifier :llm, MyApp.IntentModel, timeout: 8_000

router strategies: [:regex, :intent_dataset, :local_classifier, :llm_classifier],
  local_classifier: [min_score: 0.93, min_margin: 0.08],
  on_no_decision: :llm,
  log_decisions: true
```

The local classifier contributes scored evidence. When arbitration cannot
select an eligible candidate, the LLM classifier may choose among visible,
declared labels. Configuring a response model alone does not enable LLM routing;
the strategy (or explicit `llm_classifier?: true` in a custom pipeline) is
required. The LLM result is added as evidence and arbitration runs again.

## Visibility, thresholds and arbitration

Restrict a route to chosen strategies with `match_with:`. Input checks apply
before providers see the route:

```elixir
flow :billing do
  on :invoice,
    semantic_examples: ["Send me my invoice"],
    match_with: [:embedding, :llm_classifier],
    check: {:language, ["en", "english"]}
end
```

Interrupt rules are prioritized, then current-flow/current-scope rules, then
remaining routes. Current flow prioritization does not hide other topics.
Nested flows and mounted Activities keep their complete callback path and scope.
Label-only providers exclude ambiguous duplicate labels; native adapters can
identify rules by scoped refs. No provider can create an undeclared handler.

The default arbitrator excludes rejected, unrouteable or below-threshold
evidence. Its built-in thresholds are:

| Evidence | Minimum score | Minimum margin |
| --- | --- | --- |
| Local classifier | `0.93` | `0.08` |
| Embedding | `0.84` | `0.05` when supplied |
| Bag | `0.72` | None. |
| Jaro | `0.90` | None. |

Configure them with `local_classifier: [min_score: ..., min_margin: ...]`,
`embedding: [min_score: ..., min_margin: ...]`, `bag: [min_score: ...]` and
`jaro: [min_score: ...]` on `router` or `arbitrator`.

Selection precedence is accepted hard evidence, agreement between at least two
providers for the same scoped route, local classifier, embedding, dataset
evidence, bag, then Jaro. Native adapters have additional strength slots:
`:strong` before local classifier, `:medium` after embedding, and `:weak`
after Jaro; `:hard` participates in the initial hard-evidence step. Adapter
slots are skipped once an LLM candidate exists, while hard evidence and provider
agreement are still considered. Scores are not globally interchangeable across
providers, and declaration order is not the final ranking rule.

With the default arbitrator, accepted hard evidence lets dataset, embedding,
local classifier and native adapter stages skip later work. Bag and Jaro still
collect their inexpensive evidence. Custom arbitrators receive the complete
evidence stream unless `hard_short_circuit: true` is set. A strategy list is
therefore not a promise that every configured provider runs on each turn.

## Open chat and routing fallbacks

A Server can reply to chat whenever the router has no matching route. In this
fragment `:chat` resolves to the application's prompt and the current input
supplies its `@input` value.

```elixir
def handle_flow(:unmatched, _input, ctx), do: generate(ctx, :chat)
```

The standard result handler sends successful generated text to the consumer.
Use your application's prompt context for prior turns, such as a bounded
conversation summary passed in `assigns:`. [Prepare chat prompts](PROVIDERS.md#response-models-and-chat-prompts).

A language model can select a mission route among declared intents. An Agent
that declares `flow :work` and `on :research, semantic_examples: ["Research this topic"]`
can use `:embedding` or `:llm_classifier` with the corresponding provider.
Its Server starts the Activity in `handle_flow({:work, :research}, input, ctx)`.
To classify a turn explicitly after routing, use
`classify(ctx, input, choices: [:chat, :research], on_result: :intent)`.
The result arrives at `handle_result(:intent, {:classified, label}, ctx)`.
Write the two continuation clauses to generate a reply or start a mission.
That call supplies a decision within the current callback path. It does not
invoke a route or start an Activity on its own. [Runnable Directive example](EXAMPLES.md).

## Entry policies

Try `mix run docs/examples/entry_policies.exs` from the Spectre checkout.
The [terminal demo](EXAMPLES.md#approve-or-reject-route-entry) prints the
tree below, checks booking access and asks before opening a refund form.

Set `entry_policy` on a Server-bound Agent to choose how Spectre enters a
matched route or changes conversation topic. A flow inherits the Agent default
and a nested flow inherits its parent. An explicit `on` or `interrupt` option
overrides the inherited value for that route.

| Policy | What happens before entry |
| --- | --- |
| `:free` (default) | Spectre applies the normal routing and navigation checks. |
| `:governed` | Managed GAM must admit the request and issue a permit for this entry. |
| `:confirm` | The consumer must also show the exact GAM Presentation and obtain the user's approval. |

### Declare and inspect the routes

In your own Mix project, put the Agent in `lib/my_app/yacht_agent.ex`.
The [complete script](examples/entry_policies.exs) includes the matching
`MyApp.YachtServer` callbacks and a terminal consumer.

```elixir
defmodule MyApp.YachtAgent do
  use Spectre.Agent, server: MyApp.YachtServer
  router strategies: [:regex], log_decisions: false

  entry_policy :free

  flow :information do
    on :prices, regex: ~r/^prices$/
    on :services, regex: ~r/^services$/
  end

  flow :booking, entry_policy: :governed do
    on :availability, regex: ~r/^availability$/
    on :reservation, regex: ~r/^reserve$/
    on :cancellation, regex: ~r/^cancel booking$/, entry_policy: :confirm
  end

  flow :payments, entry_policy: :confirm do
    on :checkout, regex: ~r/^pay$/
    on :refund, regex: ~r/^refund$/
  end
end
```

Run `mix spectre.routes MyApp.YachtAgent --tree` in the project containing
that module. The task reads compiled declarations without starting a Server.

```text
MyApp.YachtAgent
 ├── information       free
 │   ├── prices        free
 │   └── services      free
 ├── booking           governed
 │   ├── availability  governed
 │   ├── reservation   governed
 │   └── cancellation  confirm
 └── payments          confirm
     ├── checkout      confirm
     └── refund        confirm
```

Both `booking` and `payments` contain routes that ask for approval.
`booking` requires it only for `cancellation`, while `payments` passes
`:confirm` to every child. To inspect handler keys, omit `--tree`. For
automation, use `--json` to read each route's `entry_policy` and `protected`
fields. [Inspect routes and callbacks](DIAGNOSTICS.md).

### Choose what needs approval

Each matched dispatch checks the route's policy, even for another request in
the same flow. Recognition alone never opens a consent request. When using
`navigate/3`, the runtime checks the destination flow, including a topic
resumed by `:leave` or `:resume`. Returning to chat uses the Agent default.
An unchanged topic and preference need no new permit. Declare `navigation:`
separately to make a flow available to `navigate/3`.

Mounted routes inherit the Agent default unless the Activity supplies its own
default or a more specific policy. A match at the Root is checked before
delegation. Input sent directly to the mount is checked there. Each permit
covers a single selection. The registered effects and their own confirmation
rules, including `protected: true`, still apply independently.

For example, use the following declaration inside `flow :payments` to let a
user open a refund form freely and require confirmation when the handler
proposes a governed operation.

```elixir
on :refund, regex: ~r/^refund$/, entry_policy: :free, protected: true
```

Changing the override to `:confirm` would ask twice, once to enter the
route and once for the operation. Neither setting registers a refund
operation or grants the authority to move money.

### Handle a decision

Managed GAM registers the required entry operations automatically. No Stack
adapter or extra Server callback is needed. Use the existing
[consumer protocol](MANAGED_GAM.md#present-consent-through-the-trusted-consumer)
to render the request, acknowledge it with `presented/2` and submit the
decision with `decide/4`. A Root request uses `nil` even if it would dispatch
to a mount. A request opened inside a mount uses that mount's ID.

Until admission, Spectre keeps the previous topic and routing preference and
does not call the destination handler. On approval, the handler receives the
original input under the decision interaction ID. Navigation continues with
`{:navigated, name}`. A refusal or expiry leaves the context in place. The
Server can handle `{:error, {:entry_denied, reason}}` in `handle_result/3`
under `:entry` for routes or the navigation continuation tag for moves.

For example, the Server can customize the response to a refusal.

```elixir
def handle_result(:entry, {:error, {:entry_denied, :rejected}}, ctx),
  do: respond(ctx, "We'll stay here.")

def handle_result(tag, result, ctx), do: super(tag, result, ctx)
```

### Resume after an interrupt

Suppose the user is in `booking`, asks for `refund` and then asks for help
before deciding. Declare a free interrupt alongside the Agent's flows.

```elixir
interrupt :help, regex: ~r/^help$/, entry_policy: :free
```

The Server suspends the refund request and runs the help handler. Any
effect proposed by that handler runs in the interrupt's own context.
To return to the request, call `resume_pending(ctx, pending.id)` and
[present the fresh request](MANAGED_GAM.md#present-consent-through-the-trusted-consumer).
Only the new presentation reference can approve entry. The refund handler
receives the original `"refund"` input.

Repeated interrupts preserve the original flow and scope for the entry
check, with or without `navigation:`. If the user instead switches from
`booking` to `information` before approving, the old entry returns
`{:error, {:entry_denied, :stale_entry}}`. Asking for help again cannot
hide that change. [Failed presentations and retries](PENDING_LIFECYCLE.md#resuming-an-entry-request).

The permit records authorization to enter. It makes no claim about the result
of the handler. Changes to the set of governed entry modes affect durable
Domain authority. See [compatibility](COMPATIBILITY.md#moving-from-053)
before upgrading a stored Agent.

## Conversational flow navigation

Run `mix run docs/examples/navigation/run.exs` for a [boat reservation with a
detour about pets](examples/navigation/run.exs). It uses the standard generation
service, a deterministic model and a small application JSON decoder. No Stack
or classifier is required.

Declare each destination in a single local top-level Agent flow with at least
one direct `on` rule. The Agent needs a Server binding. A destination is available
when at least one of its rules accepts the input's source and checks. Nested
flows, exposed Flow Ports and mounted Activities keep their regular routing
behavior and cannot be selected as destinations. The initial topic and prompt
are `:chat`. That name is reserved for the base of the navigation stack.

```elixir
flow :booking, navigation: [description: "Reservations", prompt: :booking] do
  on :check_availability
  on :create_booking
end

flow :policies, navigation: [description: "Pet rules", prompt: :pets, mode: :push] do
  on :pets
end
```

Open chat can use the response model itself to request a move. The application
chooses a decoder and explicitly accepts or declines the move in its Server.

```elixir
def handle_flow(:unmatched, _input, ctx), do: chat(ctx)

defp chat(ctx),
  do: generate(ctx, ctx.navigation.prompt, navigation: Yacht.Output, on_result: :chat)

def handle_result(:chat, {:navigate, move}, ctx), do: navigate(ctx, move)
def handle_result(:navigate, {:navigated, _}, ctx), do: chat(ctx)
def handle_result(tag, result, ctx), do: super(tag, result, ctx)
```

Use `@navigation` in the [prompt](examples/navigation/prompts/booking.text.heex).
It contains the active ID, suspended IDs and eligible choices with string
IDs and descriptions. Prompt references stay local. Keep validated details
such as passenger count in `ctx.assigns.booking`. Interpolate only relevant
fields for each topic. Navigation does not re-run memory retrieval, install
tools or change permissions. A change of topic never invokes a route handler.

If the active topic is hidden for an input, that turn gets the chat prompt
and only the suspended topics visible to that input. This fallback preserves
the stored stack. A session reset starts a new chat with an empty stack and
the same configured destinations.

Implement `c:Spectre.Flow.Navigation.Decoder.decode/1` for the format the model
emits. Return `:reply` for prose, `{:navigate, move}` for one complete control
or `{:error, reason}` for malformed or mixed output. The worker calls the
decoder on consolidated `model_output` after removing `<think>` reasoning.
A control that appears only in reasoning is never decoded. Other markup such as
`<al>` reaches the decoder unchanged. An unfinished reasoning block returns
`{:error, :incomplete_reasoning}`. A move assembled from text on both sides
of a reasoning block returns `{:error, :fragmented_control}`. A blank model
response or an empty public reply after cleanup returns `{:error, :missing_answer}`.
A valid move can still have an empty public projection. Previews are disabled.
Keep `planning: false` and use the normal proposal path for actions in a
separate step. A custom generation
service must return `{:generated, %{text: text, model_output: raw,
planning: false, proposals: []}}` or an error and honor `preview: :off`.

| Move passed to `navigate/3` | Result |
| --- | --- |
| `{:enter, "booking"}` | Replace the topic, retaining the chat base. A destination with `mode: :push` suspends the current topic. If booking is already suspended, resume it. If it is active, keep the stack. |
| `:leave` | Return to the nearest suspended topic available for this input, dropping hidden levels above it. Chat is always available. |
| `{:resume, "booking"}` | Return to a suspended booking, dropping intervening topics. Return `{:error, :flow_not_suspended}` otherwise. |

A Server can also call `navigate/3` directly with declared atoms. Use it alone
in a callback for the current input. The default continuation tag is
`:navigate`. The runtime rechecks eligibility and rejects unavailable targets,
empty pops, stacks beyond eight suspended topics and moves
during a foreground wait. Errors arrive as `{:error, reason}`. A second move
in the same interaction returns `{:error, :navigation_limit}`.

The [entry policy](#entry-policies) belongs to the destination. For example,
when leaving a help topic resumes a booking flow with `entry_policy: :confirm`,
the user sees a request to return to booking. A refusal keeps help active
and preserves the suspended booking.

At eight suspended topics the menu hides destinations requiring another push.
Replacements and resumes remain available. If an ordinary route selects a new
push destination at capacity, the Server drops the oldest suspended topic
after chat. This keeps the prompt aligned with the selected handler and
preserves the immediate return destination.

The last explicit selection sets the next router preference, whether it was an
ordinary route or a successful move. Interrupts retain priority and leave the
preference unchanged. The preference uses the selected path and its descendants.
For example, selecting `[:booking]` gives no priority to `[:other, :booking]`.
Ordinary routes into navigable topics also update the stack. A route into any
other flow, such as `account`, takes the preference but keeps the active topic
and its stack. The next move or route into a topic takes it back.

The route, effect partition and any pending approvals retain their own
identities. Inspect `Spectre.Server.status(pid).navigation` for the active and
suspended topics. A checkpoint restores them together with application assigns.

An ordinary reply takes one generation. The example uses a second generation
after moving to answer the same input with the new prompt. This second menu
has empty choices and suspended IDs. Both generations count against the
inference budget. Use `respond/2` after the move for a fixed reply if desired.

## Distinguish ambiguity and provider failures

Handle unmatched input in the Server and inspect `ctx.routing.reason`:

```elixir
def handle_flow(:unmatched, input, ctx) do
  case ctx.routing.reason do
    :ambiguous -> respond(ctx, "Do you mean pricing or account management?")
    :no_match -> generate(ctx, :understand, input: input)
    {:classifier_error, _reason} -> respond(ctx, "Recognition is temporarily unavailable.")
    _ -> respond(ctx, "Please clarify your request.")
  end
end
```

`:understand` names an application prompt. `input:` passes the input
selected by this clause to the prompt. The default `:generate` continuation
handles the resulting text or error. Customize outcomes by passing
`on_result:` and implementing the corresponding `handle_result/3` clause.

A dataset miss is ordinary absence of evidence. A provider failure can still
be followed by a successful later strategy; if recognition remains unavailable,
the cause is retained. A declared legacy `UNKNOWN` route is separate from
technical failure. `on_no_decision: :clarify` requests clarification when no
eligible evidence exists; the default `:llm` policy also clarifies if no enabled,
available classifier model can run.

## Provider and extension contracts

### Host providers

| Binding | Required module callback | Reply |
| --- | --- | --- |
| `embedding MyApp.Embeddings, opts` | `embed(text, opts)` | `{:ok, nonempty_numeric_vector}` or `{:error, reason}`. |
| `classifier :local, MyApp.LocalClassifier, opts` | `classify(text, opts)` | `{:ok, result_map}` or `{:error, reason}`. The map requires a declared `label` and boolean `accepted?`; the default arbitrator also needs numeric `confidence` (or `score`) and `margin` to accept local evidence. |
| `classifier :llm, MyApp.IntentModel, opts` | `complete(prompt, opts)` | `{:ok, label_text}` or `{:error, reason}`. Text must resolve to a visible declared label. Modules may additionally implement `complete_plan/2` to receive a typed prompt plan. |
| `intent_dataset MyApp.Dataset, opts` | `lookup(text, opts)` | `{:ok, result_map}` or `{:error, reason}`. The map requires boolean `accepted?` and a label when accepted. Lookup receives `semantic_search?: false` for exact and `true` for vector lookup. |

`opts` are keyword lists. Provider credentials, models and artifacts belong to
the host adapter. Dataset `put(text, result, opts)` is needed for custom-store
collection; review, snapshot and `clear/2` operations require their corresponding
callbacks when used. A lookup-only function is not a writable or clearable
dataset. See the [detailed provider reference](https://github.com/elchemista/spectre/blob/109684e/docs/legacy/ROUTING_0_3.md#router-options-and-adapters)
for retained tuple/function forms and optional dataset callbacks.

### Native Router Adapter

Use a native adapter when the evidence source should return scoped rule refs
rather than labels. This complete example recognizes host command strings:

```elixir
defmodule MyApp.CommandRouter do
  use Spectre.Router.Adapter, id: :commands, accept: 0.95, strength: :medium

  @impl Spectre.Router.Adapter
  @spec evaluate(Spectre.Router.Adapter.Request.t()) :: Spectre.Router.Adapter.reply()
  def evaluate(%Spectre.Router.Adapter.Request{text: text, rules: rules}) do
    command = text |> String.downcase() |> String.trim()

    results =
      rules
      |> Enum.filter(&(command in examples(&1)))
      |> Enum.take(32)
      |> Enum.map(&result(&1, 1.0, matched: command))

    {:ok, results}
  end
end
```

Register the module and declare data under its id:

```elixir
router strategies: [:regex, MyApp.CommandRouter, :llm_classifier]

flow :support do
  on :pricing, commands: ["subscription prices"],
    match_with: [:commands, :llm_classifier]
end
```

Only `id:` is required. Optional descriptor settings default to `accept: 0.0`,
`margin: nil` and `strength: :weak`. Ids must be non-reserved atoms; acceptance
and configured margin thresholds must be numbers in `0..1`.

`evaluate/1` receives text, metadata, current flow/scope, recent chat and visible
`RuleView`s. Each view exposes `ref`, label, scope, flow/path, adapter `data` and
rule options. The request excludes executable handlers and runtime capabilities.
Return `{:ok, result_or_list}`, `:skip`, `{:skip, reason}` or `{:error, reason}`.
Each result is a plain map containing only required `rule` and `score`, with
optional `margin` and `matched`; `result/2,3` builds that map. `rule` must be a
visible `{scope, label}` ref; score and any margin must be in `0..1`. A configured
margin threshold is enforced when the adapter supplies a margin. Return at most
32 distinct refs; oversized or invalid responses are rejected, not silently
trimmed.

Spectre resolves refs and derives authoritative candidates; adapters cannot
return handlers, acceptance decisions or terminal routes. Treat request text
and metadata as application data when logging. Test deterministic fixtures with
`Spectre.Router.Adapter.Conformance.run(adapter, request)`; see the
[native adapter reference](https://github.com/elchemista/spectre/blob/109684e/docs/legacy/ROUTING_0_3.md#native-router-adapters).

### Implement a decision graph in your application

Suppose the parcel desk wants to try a decision graph alongside its existing
regex for `status`. Write the questions and edges in ordinary Elixir. In this
acyclic example each question has two successors. Following them produces a leaf
such as `:damage_case`. Spectre supplies the Adapter contract and the visible
rules. The application supplies the graph and its traversal.

```elixir
defmodule ParcelSupport.Triage do
  use Spectre.Router.Adapter, id: :triage, strength: :strong

  @questions %{
    parcel: {"parcel", :damaged, :unknown},
    damaged: {"damaged", :damage_case, :late},
    late: {"late", :delivery_case, :unknown}
  }

  @impl true
  def evaluate(%{text: text, rules: rules}) do
    leaf = walk(:parcel, String.downcase(text))

    case Enum.find(rules, &(&1.label == leaf)) do
      nil -> :skip
      rule -> {:ok, result(rule, 1.0)}
    end
  end

  defp walk(node, text) do
    case Map.fetch(@questions, node) do
      {:ok, {word, yes, no}} ->
        next = if String.contains?(text, word), do: yes, else: no
        walk(next, text)

      :error ->
        node
    end
  end
end
```

Wire the adapter into the Agent. The two `triage: true` declarations make
those routes visible to it.

```elixir
router(strategies: [:regex, ParcelSupport.Triage])

flow :support do
  on(:status, regex: ~r/^status$/i)
  on(:damage_case, triage: true)
  on(:delivery_case, triage: true)
end
```

“My parcel is late” visits `:parcel → :damaged → :late → :delivery_case`.
The adapter returns evidence for that route. The arbitrator selects the route
and the Server starts work in `handle_flow/3`. For “status” the graph has no
matching leaf and the regex supplies the evidence. To change how conflicting
scores are resolved, implement the `decide/2` callback of `Spectre.Router.Arbitrator`. To change
the stages that collect evidence, implement the `call/2` callback of `Spectre.Router.Plug` and
configure a pipeline. All three extensions leave the Activity implementation
intact. [Run the parcel example](EXAMPLES.md#two-parcel-cases-in-one-conversation).

### Router plugs and custom pipelines

A plug implements `Spectre.Router.Plug`: `init(keyword)` returns its state;
`call(context, state)` returns `{:cont, context}`, `{:halt, context}` or `{:error, reason}`. Plugs work with the full router
context and are trusted application code. Use a native adapter for the narrower
read-only evidence contract.

```elixir
defmodule MyApp.SupportPipeline do
  use Spectre.Pipeline

  pipeline do
    plug Spectre.Router.Plugs.Regex
    plug Spectre.Router.Plugs.BagDistance
    plug Spectre.Router.Plugs.JaroDistance
    plug Spectre.Router.Plugs.Arbitrate
    plug Spectre.Router.Plugs.Terminalize
  end
end

# Inside the Agent:
router pipeline: MyApp.SupportPipeline
```

An explicit `pipeline:` owns the complete ordering; generated stages are not
appended. It accepts a pipeline module with `call/1` returning `{:ok, context}` or `{:error, reason}`, or a list of plug modules and
`{module, opts}` specs. Include the arbitration/terminalization stages you need.
For a native adapter in a custom pipeline, register it with `strategies:` and
call `Spectre.Router.Adapter.run(context, :commands)` from a plug.

### Custom arbitrator

Bind `arbitrator MyApp.Arbitrator, opts` on the Agent. A module implementing
`Spectre.Router.Arbitrator` must define `decide(arbitration, opts)`. The
`Spectre.Router.Arbitration` snapshot contains input, state, visible rules and
labels, candidates in evaluation order, and the original router context.

Return `{:ok, route}`, `{:llm, arbitration}`, `{:clarify, text}` or
`{:error, reason}`. Use `Spectre.Router.Candidate.to_route(candidate,
arbitration.labels)` to convert a chosen candidate. The same arbitrator runs
again after LLM evidence is added, so it must handle that second decision and
empty candidate lists. The [detailed arbitration reference](https://github.com/elchemista/spectre/blob/109684e/docs/legacy/ROUTING_0_3.md#custom-arbitrator)
contains further examples; its older handler bodies require the historical runtime.

## Evaluate without running a handler

```elixir
{:ok, receipt} = Spectre.Router.evaluate(MyApp.SupportAgent, "show prices")
```

This runs configured input/router providers and returns a bounded recognition
receipt. It does not execute the winning handler, load normal state/memory
adapters or collect new examples. Provider calls may still incur usage. See
[Routing evaluation](EVALUATION.md) for corpus comparisons. Recognition scores
do not validate downstream GAM bindings or effects.

## Pending input and governed consequences

A verified decision for a presentation can be submitted directly through
`Spectre.Server.decide/4`. The default `handle_pending/3` also handles familiar
text when the foreground wait belongs to that presentation. GAM checks the
original answer and the exact Presentation. An Activity's ordinary question
instead uses an input wait with its own revision and target.

For a new topic, `route_current_input(ctx, suspend: pending.id)` routes the same
prepared input without repeating the input pipeline. Add a durable closure
policy if the old intention should expire. See [Pending lifecycle](PENDING_LIFECYCLE.md).

Classifying or embedding does not automatically require a consent ceremony.
Governed access, disclosure or consumption still uses its governed boundary.
`protected: true` requests the standard bridge's confirmation path; a router
result never supplies a Mandate. See [GAM](GAM.md) and the
[manifesto](https://spectre.guide/en/governed-act-model).
