# ADR 0017: keys of the person

Status: accepted.

## Context

A run often needs a key that is not the agent's sign-in: a token for a private repository, or for an API. `aviary
credential set` stored one, but no variable of the run carried its placeholder, and a project's file had to name the
slot in a rule.

## Decision

1. A stored credential with a variable is a key of the person. The record holds the variable and the projects that may
   use it; the Keychain holds the key. A credential without a variable stays as it was.
2. A key needs no rule in a file. At the start the daemon makes the rules of its hosts, before the other rules. A rule
   of the configuration for the same host keeps its methods and paths and gets the key. The hosts of the agent's
   sign-in and of copied MCP servers get none.
3. The policy decides as it does for a rule that a person adds. A host it does not allow gets no key.
4. The gateway takes the hosts of a key from its record, not from the rules, so a rule cannot widen them.
5. One key serves an API and Git. The new kind `authorization` swaps the placeholder in the `Authorization` field when
   it stands alone, after `Bearer` or `token`, or as the user or password of basic sign-in, and nowhere else.
6. Git asks a credential helper that Aviary sets with `GIT_CONFIG_*` variables. It prints the placeholder.
7. Two keys that one project may use share neither a variable nor a host.

## Consequences

- No file of a project names a key, so none can take one.
- A run may reach a host because of a key. The list of rules shows it with the name of the key.
- `GIT_CONFIG_COUNT` of a run's own environment is replaced when the run has a key for Git.
