# Verifying Spectre 0.4.2

Use a fixed set of commits for core and every companion package. Package
versions are independent; [Installation](INSTALLATION.md) explains dependency
selection and source pins.

## Required checks

1. Run the supported BEAM matrix, core suite, persisted GAM projection suite,
   formatting, warning-free compilation, configured Credo, Dialyzer and ExDoc.
2. Run Ledger against real PostgreSQL, including lost connections, missing rows,
   restart and explicit storage recovery.
3. Run the complete Stack integration and the demo's precommit/browser checks
   with the candidate dependency revisions.
4. Freeze ecosystem and demo dependency pins to those commits, then verify a
   clean checkout. Keep local overrides out of the committed dependency set.
5. Inspect generated documentation, package contents, version/changelog metadata
   and source links before tagging.

[Testing](TESTING.md) contains the commands; [Production](PRODUCTION.md) contains
the runtime and deployment responsibilities. CI never publishes packages.

## Compatibility boundaries to exercise

- RAM-only agents work without Ledger or a database.
- An unnamed Activity gets its own execution reference. Two missions can run
  while the Root answers chat. Targeted replies, revision and cancellation
  preserve correlation. An admitted effect retains its original Outcome.
- Rehearse compatible Root recovery with the reviewed fingerprint migrator.
  Open a copy of a 0.4.1 mount checkpoint and verify the explicit incompatibility
  and preservation of the original store. Check historical reads separately.
- Kill a running Activity and check that its failure reaches the Root. Restart
  an opted-in failure by ref. Stop the coordinator with a waiting mount and
  check that its replacement routes the answer to the same live execution.
  [Migration](MIGRATING_TO_0_4.md) · [Testing](TESTING.md).

- Ledger-backed Domains release historical projection records after use;
  active work and full-history queries can still consume memory.
- An external approval satisfies consent only for its frozen request. It cannot
  expand the requesting agent's execution authority.
- Transport acceptance, rendering acknowledgement, consent, admission and external
  success remain different events.
- A database outage follows the configured policy. Starting a fresh RAM Domain
  cannot reuse old grants or consent, and does not merge its history back later.
- Payload callbacks control application content. Governance facts still obey GAM
  verification, and legacy inline records remain readable.
- Port legacy Instance/Run clients before changing their dependency pin.
  [Compatibility](COMPATIBILITY.md).

## Build the local package

From the Core checkout, use a fresh directory.

```sh
package_dir="$(mktemp -d)"
mix hex.build --unpack --output "$package_dir/spectre"
```

`--unpack` writes the files and package metadata into a directory so they can
be inspected. Check the packaged guides, diagrams and runnable examples
against the candidate source.
