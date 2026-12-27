# ADR 0011: the policy document

Status: accepted.

## Context

Every setting of Aviary can be changed by the person: in the files under `~/.aviary`, with a run
flag, or in a living run. A company has no way to fix a value, limit a choice or switch a feature
off. A later server must deliver the same rules without a new format.

## Decision

- One YAML document, `kind: Policy`, `schema: 1`, with `id`, `version` and three parts:
  `force` (values no level may change), `defaults` (replace the built-in defaults) and `allow`
  (per key path: a list of values, a range with `min` and `max`, or patterns for a ceiling list).
- `force` and `defaults` have the shape of the Global file and pass the same schema and meaning
  checks. A key is in `force` or in `allow`, never in both. A `defaults` value must be allowed.
- Two places: `/Library/Application Support/Aviary/policy.yaml` counts only when it and its
  folder are owned by root, not writable by group or others, and not links. Otherwise, or when
  it is absent, `~/.aviary/policy.yaml` is the person's own policy. When both exist the system
  file wins and the person's file is ignored with a notice. Aviary only reads these files.
- A policy that exists and is not valid stops every new run and says why. It never falls back to
  no policy.
- Every change to a living run and every write of a configuration file passes one gate that asks
  the run's policy. A refused change changes nothing and names the policy's id and version.
- A run records the policy it started under (id, version, source, SHA-384 of the file) or that
  there was none, and keeps that policy until it ends.

## Consequences

- A server later delivers the same document; only the source changes.
- No signature in this version: the person's own policy is self-imposed, and the system policy
  is protected by its file owner only.
- A forced list entry under the `add` rule cannot be removed or disabled by any level.
