# ADR 0010: the record format of the local log

Status: accepted.

## Context

Events live in SQLite rows whose JSON is made by the code of the day. A verifier that
re-serialises a row cannot tell a change of the code from a change of the data. A future server
must accept the same records without converting them.

## Decision

- Each event is stored as its canonical record v1: RFC 8785 JSON under the I-JSON rules (no
  integer beyond 2^53, no duplicate key, no `null`), at most 32 KB. Keys: `schema`
  (`aviary-event/v1`), `device_id`, `run_id`, `seq`, `event_id` (UUIDv7, a handle only), `ts`
  (microseconds since the epoch, UTC), `kind`, `origin`, `trust`, `outcome`, `summary`, `attrs`,
  and blob digests with their algorithm names. `source` is named `origin` and `status` is named
  `outcome` in the record.
- The exact bytes are stored in their own column. The verifier hashes those bytes and never
  re-serialises.
- `hash = SHA-384(0x00 || bytes)` (the leaf form of RFC 9162); `prevHash` is the hash of the
  run's previous record and is part of the record itself as `prev_hash` (absent for the first),
  so every hash covers its link. Every digest is written with its algorithm name.
- `(device_id, run_id, seq)` is the identity of a record.
- A seal is a record that names a chain head and carries a list of signatures, each with its
  algorithm name. A new algorithm is a new name in the list, not a new format.
- Export is JSON Lines of the canonical bytes followed by the seals. Every other form is a
  projection that carries `device_id`, `run_id`, `seq` and the hash.

## Consequences

- Runs made before this ADR are not rewritten; they are `legacy` and have no chain.
- The format allows a server, content encryption and a Secure Enclave signature later as
  additive changes.
- Agility costs one string per digest and per signature.
