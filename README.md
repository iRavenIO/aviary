# Aviary

Aviary is for developers who use Claude Code or Codex on a Mac: it runs each agent in a virtual machine of its
own, so that the agent reaches only your project and the hosts you allow, and you review its changes before
they reach your files.

There is a Mac app and a command, `aviary`. You keep talking to the agent in your own terminal. Aviary records
every network request of a run, and keeps your real keys on the Mac: the virtual machine (VM) gets
placeholders.

One choice is yours: a new run may reach any public host until you give it a list of allowed hosts. The file mode
`direct` shares the project folder itself, without a copy to review. See [Security in short](#security-in-short).

## What it looks like

A live run. You type to the agent as in any terminal:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/run-dark.png">
  <img src="docs/images/run-light.png" width="960" alt="The main window of Aviary. On the left the list of runs, in the middle the terminal of a live run in which the agent repairs a rounding fault, on the right the folder, the model, the context window and the tokens of the run">
</picture>

Its changes, before they reach your files:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/review-dark.png">
  <img src="docs/images/review-light.png" width="960" alt="The tab Changes of the same run. Two files with their added and removed lines, and the buttons Discard, Later and Approve and apply 2 files">
</picture>

Its requests, and the hosts it may reach:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/network-dark.png">
  <img src="docs/images/network-light.png" width="960" alt="The tab Network of the same run. Eight requests with time, host and status, two of them blocked, and beside them the list of four allowed hosts with a field to allow another one">
</picture>

## Who it is for

- You let a coding agent work with few questions and do not want to give it your whole Mac.
- You want to see which hosts it talked to, what it ran and what it changed.
- You set rules for a team: a [policy file](docs/policy.md) limits what a run may do.

## State

The first public download is 0.14.1, a preview: <https://aviary.iraven.io/docs/install/>. You can also build it from source.

| Part | State |
|---|---|
| The Mac app and the command, with Claude Code and Codex | Works. Needs no account |
| Rules for a Mac from a policy file | Works |
| Signing in to an Odin server of your own, with rules from it | Works when the server knows the app; rules need Odin 0.6.0 or later ([docs/server.md](docs/server.md)). An account is optional |
| Signing in to aviary.iraven.io from the app | Preview, from 0.14.2. The account is free and gives nothing more today |
| Runs on a Kubernetes cluster ([`chart/`](chart/README.md)) | Preview. The container images are not published, so you build them yourself |

Aviary sends no error reports.

## What it needs

- To run: a Mac with Apple silicon and macOS 26 or later. The first image needs about 13 GB of free disk and a
  network connection.
- To build: Xcode 27.3, Go 1.27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen). `make lint` also needs
  `golangci-lint` and Python 3. The `Makefile` looks for Go at `/opt/homebrew/bin/go`; use `make GO=go ...` for
  the one on your `PATH`. Swift packages download on the first build.

## Build and install from source

```sh
make app                # build the Go helpers and the app, signed for this Mac only
make install-preview    # build, then install
```

`make geo-data`, before that, downloads about 85 MB for the city names on the map of the Network tab. Without it the
app builds and works.

`make install-preview` **replaces `/Applications/Aviary.app`** and removes an old copy in
`~/Applications`. It links `~/.local/bin/aviary` to the command the app writes at first launch. It needs no
`sudo`. The app keeps its files in `~/.aviary-preview` and `~/Library/Application Support/Aviary Preview`.
[docs/update-and-remove.md](docs/update-and-remove.md) says how to update or remove it.

## A first run

Open the app once. Its setup window installs the command and connects an agent. It builds no image:
the first run of an agent does. The same steps on the command line, typed in a project folder:

```sh
aviary sign-in          # store a way to sign in to the agent
aviary image build      # optional: build the image now, not at the first run
aviary run -i           # start a run and attach this terminal
aviary ps               # list the runs
aviary review <run>     # open the Review window on the files the run changed
```

To give the agent one task and wait for its result, with nobody at the terminal:

```sh
aviary claude-code run --task "Fix the failing test."                        # prints the last message
aviary claude-code run --task "Fix the failing test." --output patch > fix.patch
```

The changes wait in the run's review; the project itself is not changed. The exit status is 0 when
the task succeeded. `aviary run --help` lists the others.

`aviary codex run` starts Codex. All commands and flags are in
[docs/cli-reference.md](docs/cli-reference.md).

## How a run works

1. `aviary run` or the app asks the daemon, `aviaryd`, to start a run.
2. The daemon reads the settings and the policy and freezes them for this run.
3. It makes a copy of the project. The default file mode, `isolated`, works on that copy;
   `--fs direct` shares the project folder itself.
4. It starts the network helpers. They hold the real credentials; the VM gets placeholders.
5. It boots a fresh VM, and your terminal is connected to the agent.
6. The gateway and the guest send records, which the daemon writes to a database and a local log.
7. At the end the daemon stops the VM and makes the change set. You review it, then apply or discard.

## Security in short

What Aviary does:

- The agent runs in a VM. Its traffic goes through the gateway, which applies the network rules.
- Real credentials stay on the Mac.
- In the default file mode, changes reach your project only after your review.
- Every event says who observed it: the host, or the agent's side and seen by the host.
- The local log is chained and sealed. `aviary verify` finds a changed, removed or reordered record
  up to the last seal, as long as the seals are still there. Against somebody who can write the store,
  only a seal or an export that you keep elsewhere is proof.

What it does **not** promise:

- A sealed log is not proof against software that runs as you; it can rewrite the store. Without
  the keys, whoever can write the store can remove seals and have the rest sealed again. Seals
  are not sent off the Mac. If the log cannot be written, the run pauses, unless a project switched
  that off, and then the no-loss claim does not hold for that run. What cannot be stored is
  recorded as a `loss` event.
- Deleting a run asks for an administrator's password. One password is good for five minutes, or for the
  time you set in Settings. That is a deliberate step for you, not a barrier against software running as you.
- Secret files are left out of the copy, but what is in git history stays readable.
- Data can leave inside requests to hosts that you allow.
- New runs use the open network unless you choose otherwise: the agent can then reach any public
  host. An open network and the `direct` file mode protect less than an allow list and a copy.
- A fault in a host component that reads VM output, with a sandbox escape where one applies, gives
  the attacker your user account.

The reasons are in [docs/adr/](docs/adr/README.md).

## Test and lint

```sh
swift test --filter '^AviaryRunsTests\.'    # one Swift test target
cd gateway && go test ./internal/fold       # one Go package
make test                                   # all Go, Swift and Xcode tests, no VM
make lint                                   # swift format, golangci-lint, READMEs, CLI reference
```

VM scenarios boot machines and need `AVIARY_ALLOW_VM=1`; see [tests/README.md](tests/README.md).

## Map

| Directory | Content |
|---|---|
| [`apps/`](apps/README.md) | The Mac app |
| [`cli/`](cli/README.md) | The `aviary` command |
| [`daemon/`](daemon/README.md) | `aviaryd`, the background program that runs everything |
| [`shared/`](shared/README.md) | Swift code that more than one program uses |
| [`gateway/`](gateway/README.md) | The network gateway, in Go |
| [`api/`](api/README.md) | The run API as one OpenAPI file, for runs on a cluster and on a Mac |
| [`deploy/`](deploy/README.md) | The pods of a run on a cluster and their network rules, as files with a check |
| [`chart/`](chart/README.md) | The Helm chart for a Kubernetes cluster |
| [`go/`](go/README.md) | Go libraries, such as the one that writes and checks the records of a log |
| [`guest/`](guest/README.md) | The code that runs inside the VM |
| [`imagebuilder/`](imagebuilder/README.md) | The sandboxed builder of base images |
| [`images/`](images/README.md) | The container images of a run on a cluster, as build files |
| [`helpers/`](helpers/README.md) | Small sandboxed programs, such as the diff helper |
| [`sandbox/`](sandbox/README.md) | macOS sandbox profiles of the helpers |
| [`schemas/`](schemas/README.md) | JSON Schemas of the configuration files |
| [`packaging/`](packaging/README.md) | Entitlements and files for signing |
| [`scripts/`](scripts/README.md) | Build, install and release scripts |
| [`tools/`](tools/README.md) | Generators that developers run |
| [`tests/`](tests/README.md) | Integration runner, security tests, fixtures |
| [`benchmarks/`](benchmarks/README.md) | Tools that compare an agent inside Aviary and outside it |
| [`docs/`](docs/README.md) | Guides, contracts and decisions |

## Documents

- The guide for users: <https://aviary.iraven.io/docs/>
- [docs/](docs/README.md): policy, server, formats and decisions. [docs/cli-reference.md](docs/cli-reference.md):
  every command.
- [CHANGELOG.md](CHANGELOG.md): what each version brings.
- [CONTRIBUTING.md](CONTRIBUTING.md): how to send a change.
- [SECURITY.md](SECURITY.md): how to report a fault that affects security. Do not open a public issue for it.

## Licence

Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE). The licences of the libraries in Aviary are in
[THIRD-PARTY-LICENSES.txt](THIRD-PARTY-LICENSES.txt).
