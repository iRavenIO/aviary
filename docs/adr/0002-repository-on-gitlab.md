# ADR 0002: the repository lives on GitLab

Date: 13 November 2026. Status: accepted. Decided by: Kousha Ghodsizad.

## Context

The specification does not say where the repository is hosted, but its build section (15.6) assumes GitHub-hosted macOS runners for unit tests and a self-hosted Apple silicon Mac for suites that boot VMs.

## Decision

The repository is `koushamad/aviary` on GitLab. The local checkout is `~/Sites/Gitlab/koushamad/aviary`. There is one branch, `main`.

## Consequences

- Continuous integration has to be defined for GitLab. Unit tests need a macOS runner; suites that boot VMs or build images need a self-hosted Apple silicon Mac in any case, because hosted runners are VMs themselves. This is decided in milestone M0.
- The project was created private on 13 November 2026 and `main` was pushed. Making it public is still open. The licence is Apache-2.0 since 19 December 2026 (amendment C93).
