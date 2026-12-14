# Verifying Spectre 0.5.2

## Core package checks

1. Run the supported BEAM matrix, Core suite, persisted GAM projection suite,
   formatting, warning-free compilation, configured Credo, Dialyzer and ExDoc.
2. Exercise the checkpoint and runtime cases below.
3. Build HexDocs and the local Hex package. Inspect the package contents,
   version, changelog and source links before tagging.

See [Testing](TESTING.md) for commands and [Production](PRODUCTION.md) for
deployment responsibilities. Publishing packages is a separate maintainer step.

### Compatibility boundaries to exercise

- RAM-only agents work without Ledger or a database.
- Reopen a copy of a 0.5.0 disk checkpoint with 0.5.2. Verify that a retry of
  a keyed submission returns its original ID, including after the key moves
  to a page. Recover an uncertain Attempt twice and check the effect only
  ran once. [Storage compatibility](COMPATIBILITY.md#upgrading-existing-stores).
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
- An external approval satisfies consent only for its frozen request. It cannot
  expand the requesting agent's execution authority.
- Transport acceptance, rendering acknowledgement, consent, admission and external
  success remain different events.
- Payload callbacks control application content. Governance facts still obey GAM
  verification, and legacy inline records remain readable.
- Port legacy Instance/Run clients before changing their dependency pin.
  [Compatibility](COMPATIBILITY.md).

## Companion package validation

When verifying a coordinated release, select and pin the Core and companion
commits used by the demo and ecosystem. Check each package's constraint against
the selected Core version. Verify a clean checkout so local overrides stay out
of the committed dependency set. [Installation](INSTALLATION.md).

- Run Ledger against real PostgreSQL, including lost connections, missing rows,
  restart and the explicit recovery policy. A fresh RAM Domain starts with its
  own grants and consent and carries a separate history.
- Check that Ledger-backed Domains release historical projection records after
  use. Active work and full-history queries can still consume memory.
- Run the complete Stack integration and the demo's precommit and browser
  checks against the pinned candidate revisions. [Integration testing](TESTING.md).

## Build the local package

From the Core checkout, use a fresh directory.

```sh
package_dir="$(mktemp -d)"
mix hex.build --unpack --output "$package_dir/spectre"
```

`--unpack` writes the files and package metadata into a directory so they can
be inspected. Check the packaged guides, diagrams and runnable examples
against the candidate source.
