# aviary-run

Starts a run at a place from a shell or a pipeline, and gets back what came out.

## What is here

| File | Content |
|---|---|
| `main.go` | The commands, their answers and the exit status |
| `job.go` | The options of `create`: what is asked and what is sent |
| `secret.go` | `secret set`, `remove` and `rights`, and how a value is read |
| `echo_*.go` | Turns the echo of the terminal off and on again |
| `screen.go` | Keeps the words of this program and those of the run apart |
| `width_*.go` | How wide the terminal is |

## The file of a place

Write it once, with a fingerprint that you got from the person who runs the cluster
(`status.coreFingerprint` of the `ClusterPolicy`), not from the place itself. Paths are seen from its folder.

```json
{
  "server": "https://runs.example.com",
  "ca_file": "ca.pem",
  "token_file": "token",
  "fingerprint": "sha384:...",
  "identity_file": "core.json",
  "created_by": "system:serviceaccount:ci:build"
}
```

`ca_file` and `token_file` can be left out. Without `fingerprint` and `identity_file` no secret can be sent and no log
can be checked. `created_by` is the name under which the cluster knows you. Ask the cluster itself for it
(`kubectl auth whoami`), not `server`. Without it no secret can be sent: the core signs who created a run, and a secret goes to
a run of your own only.

### A core on a cluster

With `key_file` the place is a core itself. It knows you by a key, and you know it by the fingerprint.

```sh
aviary-run key --to key.pem     # writes the key and prints the public one
kubectl create -f access.yaml   # a RunAccess with that publicKey, the run, role "use" and validMinutes
```

```json
{
  "relay": "https://kubernetes.example.com:6443/api/v1/namespaces/aviary-system/services/relay:session/proxy",
  "ca_file": "kubernetes-ca.pem",
  "token_file": "token",
  "key_file": "key.pem",
  "fingerprint": "sha384:...",
  "identity_file": "core.json"
}
```

`ca_file` and `token_file` are those of the Kubernetes API, and go no further. While `kubectl proxy` runs, `relay` can be
`http://127.0.0.1:8001/api/v1/...` without both. Inside the cluster `"server": "https://core.aviary-system.svc:8443"` stands in
place of `relay`, without `ca_file` and `token_file`. `identity_file` is what `aviary-core identity` prints.

With `api` and `namespace` the place is a cluster that you reach directly. `create` then writes the `Run` and a
`RunAccess` for the key with your own rights, and `stop` takes back a run that has not begun. `api` is the address of the
API server, and `relay` lies under it.

```json
{"api": "https://kubernetes.example.com:6443", "namespace": "team",
 "relay": "https://kubernetes.example.com:6443/api/v1/namespaces/aviary-system/services/relay:session/proxy",
 "key_file": "key.pem", "ca_file": "ca.pem", "token_file": "token",
 "fingerprint": "sha384:...", "identity_file": "core.json"}
```

`status`, `follow`, `result` and `verify` work this way. `follow` shows the states and says that the output is not whole,
because the keeper has the output and not the core.

`create --follow` and `follow` ask the keeper for the output from the first state of the run on, before the program
starts, so that the output of a quick program arrives too.

A program that is over when the output is first asked for, as for a `follow` started later, has a keeper that shows
nothing more, and the core keeps no copy of the output. `follow` then says on the error output "The output of this run is not kept on the cluster; its record and files are.", and
ends with the program's exit status.
With `create --resumes <run>` an agent goes on with the conversation and the files of an ended run of the same person. The state is kept
for as long as the results are. What a run without one says stands in its log.

With `create --paused-status 75` a program that ends with the status 75 says that it waits for a person. The run then is
`completed` with the reason `paused` in place of `exited`. Nothing goes on by itself: start a new run with the result of
this one.

A program that a signal ended gives 128 and the number of the signal, as in a shell. A run that failed ends with 70.

## The sign-in of this machine for a run on a cluster

Claude Code and Codex can use the sign-in that they have on this Mac. It stays here, and `aviary-run line` makes the calls to the
model: see [keys](../../../../docs/keys.md). Both read the folder `Resources` of the installed app, or of `--app`.

```sh
aviary-run create --place place.json --agent codex --prompt-file task.txt --line run.line --secret name=model,slot=openai-chatgpt,choice=chatgpt-mac
aviary-run line --place place.json run.line
```

## A live copy of a folder

`create --live <folder>` lets a run on a cluster work on a live copy of a folder of this machine, `line` holds it, and `files` shows its
state, decides a conflict and undoes it. See [the guide](../../../../docs/live-copy.md).

## A key for a run on a cluster

A place of a cluster (`api`, `namespace`, `relay`) can keep a key for the runs of the team. The machine of a run gets a
placeholder, and the injector beside it puts the key into one header of requests to one host.

```sh
aviary-run secret set anthropic --place place.json --host api.anthropic.com
aviary-run secret rights anthropic --place place.json | kubectl apply -f -
aviary-run create --place place.json --secret name=model,from=anthropic,host=api.anthropic.com,header=x-api-key,variable=ANTHROPIC_API_KEY -- true
```

A run also needs a network rule for that host (`--set run.network.allow=...`), and the cluster must allow keys for
runs, which its administrator decides: see the [chart](../../../../chart/README.md).

With `from=`, `--secret` takes exactly one `host=`, a `header=` and a `variable=`. A `format=`, where given, ends with
`{secret}`, as in `format=Bearer {secret}`. No keeper takes another shape, so the client refuses it.

- `set` asks for the value with the echo off, or reads it from standard input when that is no terminal:
  `aviary-run secret set anthropic --place place.json --host api.anthropic.com < key.txt`. It takes 8 to 16384 characters
  of ASCII without spaces. There is no option for a value, and no message repeats one, or what the server said.
- `set` writes over nothing. `--replace` changes the value of a Secret that `set` made; new runs take it. `remove`
  deletes such a Secret. A Secret that somebody else made is left as it is by both.
- `rights` prints a Role with `get` on this one Secret and its RoleBinding for the operator. It asks nobody and changes
  nothing.
- You need the right to `create`, `get`, `patch` and `delete` Secrets in the namespace for these commands, and `get` on
  the Secret to start a run that names it.
- `create --env` warns when a name has `KEY`, `TOKEN`, `SECRET` or `PASSWORD`, or a value begins as a known key does. It
  names the variable only, and the run goes on.

## How to use it

```sh
make build-go
export AVIARY_PLACE=~/places/build.json
.build/go/aviary-run create --files in.tar.gz --env CI=true \
  --secret name=npm,host=npm.example.com,header=authorization,format='Bearer {secret}',env=NPM_TOKEN \
  --output /workspace/report.txt --follow -- make test
.build/go/aviary-run result --to out run_01K7ZC4Q8R2M5T9V3X6Y0B1D2E
.build/go/aviary-run verify run_01K7ZC4Q8R2M5T9V3X6Y0B1D2E
```

`create` prints the id of the run. `aviary-run help` lists all commands and options.

## Rules

- The value of a secret comes from a variable, a file, or for `secret set` a terminal or standard input. It never comes from
  the command line and is never shown.
- What the run writes has every control character as an escape, such as `\u{1B}`. On a terminal, and on the error
  output, each of its lines begins with `| `, so that it cannot be taken for a line of this program. A line that is
  longer than the terminal is broken, and each piece is marked. `--raw` gives the
  bytes as they are; use it only for a program you trust, or into a file.
- `--json` gives one JSON object on each line. The bytes of the program are base64 there.
- With `--key` a second call never starts a second run. A prompt and variables get a new random part each time, so
  with them the second call is refused as another request.

| Status | Meaning |
|---|---|
| that of the program | `follow` and `create --follow`, when the program ran to its end or a person stopped it, and its output was shown or is not kept. 128 and the number of the signal when a signal ended it |
| 0 | Good |
| 64 | Wrong command line, or a file of the place that cannot be used |
| 69 | The place cannot be reached, said no, or is not the pinned one |
| 70 | The place failed the run or interrupted it (a time limit, a lost keeper or machine, no start); its output or its result is not whole; the log is not good; or a file cannot be written |
| 71 | `verify`: the log was deleted, and the core signed that. Nobody can say any more what was in it |

A program can end with 64, 69, 70 or 71 too. `--json` tells them apart.

`follow` waits after the end of the run as long as output comes, and gives up after 10 seconds of silence.

## How to test it

`cd go/client && GOWORK=off go test ./cmd/...`. With a real core: `cd go/core && GOWORK=off go test -run AviaryRun ./cmd/aviary-core`.

## Not finished

A session with the keeper of a run is not there yet, so on a cluster no output, no `stop`, and no secret whose value the
client sends: only one that `secret set` stored (`from=`). No input to the program and
no run with a terminal; see
[`go/client`](../../README.md).
