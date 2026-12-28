# Compatibility in Spectre 0.5.4

For 0.4.1 Agents, see the [mount API changes and checkpoint error table](MIGRATING_TO_0_4.md#upgrade-an-existing-agentserver). A Root checkpoint, a mounted continuation and canonical GAM history have separate recovery contracts.

## Moving from 0.5.3

[Entry policies](ROUTING.md#entry-policies) default to `:free`. The
`entry_policy` option is now reserved for the DSL. Enabling or removing
`:governed` or `:confirm` changes the registered entry operations and hence
the authority fingerprint of a persistent Domain. Plan an explicit migration
before changing that set. Existing free Agents keep their operation set.
The routes task adds `--tree` and a JSON `entry_policy` field.

When an interrupt runs on an Agent with governed entry, the checkpoint can
also retain the preceding flow and scope in `interrupted_route`. Older
checkpoints without this optional field use the saved current flow and
scope. If these no longer match a suspended request, start a new request.

Conversational navigation is opt-in. The `navigation:` option on a flow or
generation is now reserved for this feature. Agents without a catalog omit
navigation from checkpoints. An older projection without a navigation field
starts at chat when navigation is enabled and keeps its last route as the
routing preference. Changing a compiled Agent or
Server still requires the usual [checkpoint migration](AGENT_SERVER.md#checkpoints-and-reconciliation).
Update or remove saved topics in the migrator when removing destinations.

## Moving from 0.5.2

Server-bound Agents now reject `protect`, `policy`, `before_action`,
`after_action`, `idle`, `shutdown` and `approval_pending_reply`. These declarations
had no Server enforcement. A late Server binding checks the same metadata on
startup. Review [the DSL migration](DSL.md#migrating-route-bodies) before deploying.

**Back up the entire Domain before the first write.** The local coordination
store reads older `SPSS1` snapshots. The first successful mutation replaces
one with an `SPSL1` log that older Spectre releases cannot read, even with
`submission_hot_keys: :infinity`. Keep a single writer per path. The log syncs
each changed key and replaces the file with a compact snapshot after 64
appends or before exceeding twice the configured payload budget plus framing.
Recovery discards a partial final append. This includes a plausible last record
that reads as all zeros or has zero-filled trailing sectors after a power loss.
Zeroing the same bytes after a successful write is indistinguishable and can
also roll back the last record. Other checksum errors stop startup. Keep free
space for both the log and the replacement file.

Rollback requires restoring a coherent pre-upgrade backup and reconciling
external work. This change applies to the local coordination file only.
Canonical GAM history keeps its own storage format.

## Upgrading existing stores

Existing Stack packages declaring `~> 0.5.0` accept 0.5.4. Keep the same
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
