# Crash-atomic changesets across per-buffer journals

Status: **designed, not implemented.** In-memory multi-buffer changesets are
atomic. `core-apply-changeset` currently rejects any journal-enabled target so
crash recovery cannot claim weaker semantics than the live editor.

## Why a marker in every buffer WAL is insufficient

Each buffer owns a separately flushed WAL. Writing a prepared transaction to
every file is safe, but writing a commit marker to every file is not: the
process can die after marker A reaches disk and before marker B does. Independent
recovery would then apply A and discard B—the exact partial refactor the
changeset boundary exists to prevent.

Mixing journaled and non-journaled targets is also not crash-atomic. After a
crash, prepared journaled buffers could recover while an unjournaled target has
no durable state. Group-WAL support must therefore require that either every
changed target is journaled or none is.

## Required format

Use one session-level commit ledger as the sole commit point:

1. Assign the changeset's existing `changeset-N` identity.
2. Append a `PREPARE` record to every target buffer WAL. It contains the group
   identity, ledger identity/path, target version, author, kind, resulting
   length, and exact replacement deltas. Flush every WAL.
3. Append one `COMMIT changeset-N` record to the session ledger and flush it.
   This single durable append is the linearization point.
4. Publish every already-constructed rope snapshot in memory.

Recovery parses ordinary transactions as today. It retains prepared records
without applying them, loads the referenced ledger, and replays a prepared part
only when that ledger contains the matching commit identity. A torn prepare or
missing commit is ignored. A durable commit is replayed even if the process died
before publishing the live snapshots.

The ledger needs the same bounds checks and torn-tail behavior as buffer WALs.
Its location must be session configuration, not inferred from one buffer path:
inference breaks when buffers journal to different filesystems or recovery moves
a WAL. The server should create the ledger before accepting journal-enabled
changesets and retain an immutable ledger identifier in each prepare record.

## Tests required before removing the rejection

- crash before any prepare: neither buffer recovers the changeset;
- crash after one/all prepares but before ledger commit: neither recovers it;
- crash after ledger commit but before live publication: both recover it;
- normal commit: both recover identical group identity, author, and bytes;
- torn prepare and torn ledger tails retain the last fully committed state;
- one stale part writes no prepare record;
- mixed journal authority is rejected before any write;
- recovery with a missing or mismatched ledger fails closed.

Until these pass, `journal-group-unsupported` is the intentional boundary.
