# Installation

Spectre requires Elixir `~> 1.19` and installs Vettore and ExGAM automatically. JSON uses
Elixir's standard `JSON` module; applications using Jason directly must declare
Jason themselves.

Mounting a process-based Activity reuses the root AgentServer's Stack resources and
automatic GAM Domain. Install packages once in the selected Stack, select that
Stack with `use Spectre.Server, tools: MyApp.AI` in each callback module, and
declare the mount's permitted `governed:` operations. Each Activity has its own
runtime state and checkpoint; no second GAM installation, Domain or Host is
required. See [mounted Activities](ACTIVITY_MOUNTS.md).

For the first conversation you can omit `stack:` on the Agent and `tools:` on the Server. Add them when the application installs a package. [Integrate your own Elixir library](CUSTOM_STACK_TOOLS.md).

## Dependencies

Use this constraint for the Hex package. To try the current checkout from
Git, see [Install from Git](#install-from-git).
[Migration](MIGRATING_TO_0_4.md) covers existing applications.

```elixir
defp deps do
  [
    {:spectre, "~> 0.5.1"}
  ]
end
```

Add the companion packages your Stack installs. Check that each package's
declared Spectre constraint includes `0.5.1`. Commit `mix.lock` to keep
dependency versions reproducible.
[Stack tools](STACK_TOOLS.md) and each package's installation guide cover configuration.

## Upgrading a durable AgentServer

For 0.5.0, review [checkpoint and rollback compatibility](COMPATIBILITY.md#upgrading-existing-stores)
before enabling field-based keys or archiving older submissions.

Rehearse the upgrade on a copy of the coordination and GAM stores. The Root
checks its definition fingerprint. A compatible application-level change can
use `checkpoint_migrator:`. A 0.4.1 mounted checkpoint stored only under its
old key produces `:incompatible_0_4_1_mount_checkpoint` before a new mount
checkpoint is written. For existing mounted work, resolve pending effects in
the originating version before starting a fresh session. [Migration and recovery errors](MIGRATING_TO_0_4.md#opening-existing-data).

## Upgrading GAM to ExGAM

Spectre 0.5.1 requires `{:ex_gam, "~> 0.1.2"}` and manages the Domain for the
AgentServer. If your application still locks ExGAM 0.1.1, run
`mix deps.update spectre ex_gam` after updating your Spectre requirement.
Recovery uses `ExGAM.attempt_history/2` to read a single Attempt in its Scope.

Applications submit, revoke and resolve Duties through
`Spectre.GAM`. A storage integration uses `Spectre.Server.Store` for the host
contract, `Spectre.GAM.History` for canonical history, `Spectre.GAM.Projection`
for stored rows and `Spectre.GAM.Value` for canonical encoding and digests.

Stop the old Domain writer before reopening shared history. Keep the Domain
reference, storage options and authority configuration. On cold startup the
engine verifies the canonical ledger and rebuilds derived projection rows.
Use `Spectre.GAM.Projection.load_event/0` for projection-load telemetry.
[Storage contracts](DOMAIN_STORAGE.md) · [GAM in Spectre](GAM.md).

## Install from Git

To try the current development version, use
`{:spectre, github: "elchemista/spectre", branch: "main"}`.
For a reproducible source dependency, select a reviewed commit:

```elixir
{:spectre, github: "elchemista/spectre", ref: "COMMIT_SHA"}
```

Replace `COMMIT_SHA` with the commit you reviewed. The standalone demo keeps
its tested Core and companion revisions in its own
[0.4.2 branch manifest](https://github.com/elchemista/demo_spectre/blob/0.4.2/spectre.lock.exs).

```sh
mix deps.get
mix compile
```

This is an application dependency, not a Stack declaration. `install` then
connects that package's capabilities inside your compiled Stack. Follow its
README for configuration; most packages also retain a standalone API.

## First run

Use [Getting started](GETTING_STARTED.md) for the Lens/Kinetic email workflow
and its host configuration. For a separate model-free installation smoke check
from the core repository, run:

```sh
mix run docs/examples/agent_server_quickstart.exs
```

It requires no model API key. Generation, embedding and browser examples need
real provider adapters and host configuration; installing a package alone does
not provide those credentials.

## OTP supervision

Starting the Spectre application starts its shared registries, task supervisors
and GAM infrastructure. Your application owns Stack resources, conversation
owners and configured stores. Once `MyApp.AI` and `MyApp.SupportAgent` are
defined, a supervision tree can include:

```elixir
children = [
  {Spectre.Stack.Runtime, stack: MyApp.AI, name: MyApp.AIRuntime},
  {Spectre.Server,
   id: :support_agent,
   agent: MyApp.SupportAgent,
   stack_runtime: MyApp.AIRuntime}
]
```

For multiple Server children, use distinct `id:` values. For per-subject dynamic
ownership, `Spectre.summon(agent: MyApp.SupportAgent, subject: subject_id, ...)`
uses the Server registry when the Agent has a `server:` binding. Ownership is
local to the BEAM node; the subject identifier is not authentication.

Installed resources use a stable Stack runtime name, not a PID in portable
state. Credentials belong in runtime package configuration, not immutable
Stack definitions or conversational `assigns`. See [Stack tools](STACK_TOOLS.md).
For consequential operations, configure registered effects, authenticated identity
and `gam: [operations: ...]`. AgentServer automatically provisions its GAM Domain
and coherent default coordination stores. The default is ephemeral; select
`gam: [storage: {:disk, path}, ...]` for durable history and recovery. A minimal
startup grants no application effects. See [GAM](GAM.md) and
[Agent and Server](AGENT_SERVER.md).

## Formatter and diagnostics

```elixir
# .formatter.exs
[
  import_deps: [:spectre],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]
]
```

`mix spectre.doctor --agent MyApp.SupportAgent --strict` checks compiled
contracts. It is not a live health check of providers, external executors or
stores. Run application-specific connection, authorization and recovery checks.

Vettore's classifier math and built-in Flat scans use automatic GPU selection
with CPU fallback. Optional normalization configuration remains:

```elixir
config :vettore, gpu: :auto, gpu_fallback: :cpu, gpu_min_size: 1_000_000
```

A GPU is not required. Embedding adapters and local training artifacts are
configured separately; see [Training](TRAINING.md).

## Remaining on 0.3

An existing application can keep its `{:spectre, "~> 0.3.4"}` dependency and
[0.3 tutorial](https://github.com/elchemista/spectre/blob/0.4.0/docs/legacy/GETTING_STARTED_0_3.md). That API does not include the new
AgentServer/tool-helper contracts. Follow [Migration](MIGRATING_TO_0_4.md) before
changing runtime ownership or persisted state.
