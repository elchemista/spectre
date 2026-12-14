# Compatibility in Spectre 0.5.2

For 0.4.1 Agents, see the [mount API changes and checkpoint error table](MIGRATING_TO_0_4.md#upgrade-an-existing-agentserver). A Root checkpoint, a mounted continuation and canonical GAM history have separate recovery contracts.

## Upgrading existing stores

Existing Stack packages declaring `~> 0.5.0` accept 0.5.2. Keep the same
identity, operation configuration and storage when reopening a Domain.
Test recovery on a copy before changing operation authority. Ordinary tasks
require no new configuration.

Back up the checkpoint, coordination store, GAM history and any detached
payloads together. Version 0.5.1 reads flat submission indexes from 0.5.0.
Older readers cannot open checkpoints with archived submission pages or
field-based operation keys. If you need a rollback window, set the Server
option `submission_hot_keys: :infinity` before the first upgrade and defer
field-based keys. This setting prevents new pages and leaves existing pages
intact. For rollback after conversion, restore a coherent backup and reconcile
any external work since that backup before accepting more requests.
[Submission keys and storage](MANAGED_GAM.md#keep-the-checkpoint-small).

## Migrating an Instance application

Spectre 0.5.0 runs conversations through AgentServer. It removes the Instance, Session, Run, Work and Vigil runtimes and the associated definition activation and reflection APIs.

| Previous entry point | Migration |
| --- | --- |
| `Spectre.instance` and `ensure_instance` | Bind the Agent with `server:` and call `Spectre.summon(agent: Agent, subject: subject, consumer: consumer)`. |
| `ask`, `turn` and `stream` | Submit input with `Spectre.Server.input/2` and receive responses through the configured consumer. |
| `execute`, policy continuations and direct effects | Implement Server callbacks and declare consequential operations through managed GAM. |
| Work and Vigil controllers | Port the application workflow to Server callbacks or supervised Activities. |

Existing Instance checkpoints require an application-specific data migration. AgentServer checkpoint migration covers the Server format. Keep a dependency pin to the release that currently runs your application until its integrations and data have been migrated. Pulse and Ledger integrations that still call Instance APIs also need to move to AgentServer.

See the [migration walkthrough](MIGRATING_TO_0_4.md), [Server recovery](AGENT_SERVER.md#checkpoints-and-reconciliation) and [archived Instance reference](https://github.com/elchemista/spectre/blob/0.4.0/docs/legacy/README.md).
