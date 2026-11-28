# Migrating an Instance application

The current development version runs conversations through AgentServer. It removes the Instance, Session, Run, Work and Vigil runtimes and the associated definition activation and reflection APIs.

| Previous entry point | Migration |
| --- | --- |
| `Spectre.instance` and `ensure_instance` | Bind the Agent with `server:` and call `Spectre.summon(agent: Agent, subject: subject, consumer: consumer)`. |
| `ask`, `turn` and `stream` | Submit input with `Spectre.Server.input/2` and receive responses through the configured consumer. |
| `execute`, policy continuations and direct effects | Implement Server callbacks and declare consequential operations through managed GAM. |
| Work and Vigil controllers | Port the application workflow to Server callbacks or supervised Activities. |

Existing Instance checkpoints require an application-specific data migration. AgentServer checkpoint migration covers the Server format. Keep a dependency pin to the release that currently runs your application until its integrations and data have been migrated. Pulse and Ledger integrations that still call Instance APIs also need to move to AgentServer.

See the [migration walkthrough](MIGRATING_TO_0_4.md), [Server recovery](AGENT_SERVER.md#checkpoints-and-reconciliation) and [archived Instance reference](https://github.com/elchemista/spectre/blob/0.4.0/docs/legacy/README.md).
