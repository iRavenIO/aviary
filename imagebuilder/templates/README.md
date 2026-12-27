# templates

The cloud-init templates of a Linux base image. They say what the first boot installs and how the
guest is set up.

## What is here

| Path | Content |
|---|---|
| `base-user-data.tmpl` | Users, packages, the guest program and its service, per agent (Claude Code or Codex) |
| `meta-data.tmpl` | Instance id and host name |
| `pins.json` | The pinned downloads, written from `internal/seed/pins.go`. The daemon reads it for the image key. Do not edit it by hand |

## How to use it

They are Go templates. `internal/seed` renders them; the program takes their folder as
`seed -templates <dir>`.

```sh
cd imagebuilder && go test ./internal/seed
```

## Depends on / used by

- Rendered by [`internal/seed`](../internal/seed/README.md).
- [`project.yml`](../../project.yml) copies them into `Contents/Resources/cloud-init` of the app.
- [`tests/security/sandbox-imagebuilder.sh`](../../tests/security/sandbox-imagebuilder.sh) copies
  them as input.

## Rules here

- The image has no default user. uid 1000 belongs to `agent`.
- The agent has no standing `sudo` rights: root comes only on request.
- Every template value is required, so a missing one fails the render.
- `ssh` in the VM accepts the first key of a host and refuses a changed one, since an agent cannot
  answer the question. The file is `/etc/ssh/ssh_config.d/50-aviary.conf`.

## Tests

The command above checks the rendered seed.
