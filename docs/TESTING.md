# Testing Spectre 0.5.2

The CI workflow is the source of truth for release checks. It tests Elixir
`1.19.x` / OTP `28.x` and Elixir `1.20.x` / OTP `29.x`. Use separate build
paths when switching toolchains. Run suites sequentially within a checkout
or give concurrent VMs separate working directories. ExUnit's `@tag :tmp_dir`
uses paths under the checkout's `tmp/`, even with distinct `TMPDIR` settings.

## Core checks

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix test
SPECTRE_TEST_PROJECTION=1 mix test test/server test/server_gam_test.exs
mix credo
mix dialyzer
mix docs --warnings-as-errors
```

CI uses the configured Credo priority threshold. `mix credo --strict` is an
additional advisory pass. The coverage gate is **95%**; keep meaningful tests
for behavior and failure paths rather than lowering the threshold or hiding
modules.

For the coverage CI cell, regenerate every export from the same source revision:

```sh
mix test --cover --export-coverage ram
SPECTRE_TEST_PROJECTION=1 mix test test/server test/server_gam_test.exs --cover --export-coverage projection
```

Then run `mix test.coverage` in core. Only the two core exports contribute to
this gate; no Ledger, database or companion package is required. Archive or remove
earlier `cover/*.coverdata` exports before starting a new source revision.
The [ExGAM repository](https://github.com/elchemista/ex_gam) runs the standalone
kernel suite.

## Examples and complete Stack

```sh
mix run docs/examples/agent_server_quickstart.exs
mix run docs/examples/parcel_support.exs
mix run docs/examples/core_agents/run.exs
mix run docs/examples/external_approval.exs
```

The scripts cover local recognition, an application-defined decision graph,
two concurrent parcel Activities, model-backed replies, a reusable Documents
Flow and two-agent consent. For chat and parallel Directive work, check out the
revisions pinned in the [demo manifest](https://github.com/elchemista/demo_spectre/blob/0.4.2/spectre.lock.exs).
Run these commands from the Directive checkout with its matching Core alongside it.

```sh
SPECTRE_PATH=../spectre mix run examples/agent_server_activity.exs
SPECTRE_PATH=../spectre mix test test/directive_activity_test.exs
```

For a durable upgrade, the Core `test/server/tool_runtime_test.exs` suite
contains a checkpoint captured with Spectre 0.4.0. After an explicit migration,
the Server reports `:tool_contract_changed` for the pending request against
the changed package binding. The same suite checks that a compatible binding
can replay a safe request with its original command ID.
`test/server/checkpoint_route_migration_test.exs` covers invalid migrations and
checks the stored values stay intact.

For 0.5.2, `test/server/checkpoint_index_test.exs` compares mixed-length
rolling windows with the v1 encoder, including restart and byte limits.
`test/server/stream_http_test.exs` uses a local HTTP server that withholds
the final HTTP chunk, while `test/server/transport_guard_test.exs` checks
cleanup on completion and interruption. See [profiling](OTP_PROFILE_0_4.md)
for full-window, concurrent and long-running probes.

For 0.5.1, `test/server/cold_vm_recovery_test.exs` verifies that a fresh VM can
reopen archived keys. `test/server/managed_operation_test.exs` checks recovery
by command ID, including a refusal after a presentation is renewed.

For the 0.5.0 upgrade boundary, `test/server/checkpoint_routing_test.exs` covers
legacy-only mounted keys. `test/server/gam_consent_boundaries_test.exs` and
`test/server/managed_runtime_test.exs` cover incompatible journal and execution records. `test/server/activity_mounts_test.exs`
and `test/server/runtime_activities_test.exs` exercise monitoring, retry and
recovery. [Upgrade expectations](MIGRATING_TO_0_4.md#opening-existing-data).

The external-approval example uses two agents and independent Domains without
Pulse. The multipackage suite belongs to
[spectre_ecosystem](https://github.com/elchemista/spectre_ecosystem/tree/main/integration/stack_tools),
where it exercises the packages against a selected core revision. Package-specific
integration tests run in their owning library: PostgreSQL in
[spectre_ledger](https://github.com/elchemista/spectre_ledger), approval transport
in Pulse, browser adapters in Lens, and the corresponding tests in other packages.

The [demo's verification guide](https://github.com/elchemista/demo_spectre/blob/0.4.2/docs/VERIFICATION.md)
covers its PostgreSQL, fresh-process queries and browser tests. The
[ecosystem repository](https://github.com/elchemista/spectre_ecosystem) checks
pinned package combinations and clean checkouts.

## Optional native and performance tests

```sh
ERL_FLAGS='+S 2:2' mix run bench/profile_activity.exs ram 256
```

The native embedding CI job checks out the pinned ExFastembed revision in the
workflow and sets `SPECTRE_EX_FASTEMBED_PATH` and
`SPECTRE_REAL_EMBEDDING_TESTS=1`. Its command is:

```sh
mix test test/real_ex_fastembed_semantic_cache_test.exs --include real_ex_fastembed
```

Use the dedicated lockfile selected by that profile; keep native builds separate
from ordinary test builds. [Profiling](OTP_PROFILE_0_4.md) describes memory and
reduction probes. The [migration guide](COMPATIBILITY.md) covers earlier Instance deployments.

## Package checks

The package CI builds documentation with warnings treated as errors and checks
that generator templates and runnable examples are included while tests and
internal design records are excluded. These are local build checks; no CI job
publishes a package. Tags and publication are separate maintainer steps.
