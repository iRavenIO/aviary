# aviary-core

The program of the core: it keeps the log and the files of all runs of a cluster. One runs at a time.

## Start

```sh
cd go/core && GOWORK=off go build -o /tmp/aviary-core ./cmd/aviary-core
mkdir -m 700 /tmp/core /tmp/core/keys /tmp/core/data /tmp/core/place /tmp/core/place/configmaps
/tmp/aviary-core make-keys /tmp/core/keys
/tmp/aviary-core --data /tmp/core/data --keys /tmp/core/keys --place-folder /tmp/core/place
```

Without `--place-folder` it runs in a pod and reads the cluster ([`cluster`](../../cluster/README.md)).

| Flag | Default | Meaning |
|---|---|---|
| `--system-namespace` | `aviary-system` | The namespace of the operator, the relay and the core |
| `--listen-records` | `:8445` | For keepers ([`SPEC.md`](../../SPEC.md)) |
| `--listen-calls` | `:8443` | For clients of the run API ([`runapi`](../../runapi/README.md)) |
| `--listen-health` | `:8081` | `/healthz`: not stopped. `/readyz`: open and not stopped |
| `--data` | `/var/lib/aviary` | The volume |
| `--keys` | `/etc/aviary/keys` | `ml-dsa-87`, `ecdsa-p384` and `store-key`. Not on the volume |
| `--new-seal-keys` | None | The fingerprint of new seal keys, once, when the change is meant. Without it the core refuses keys that its volume does not know |
| `--result-days` | 30 | How long the results and saved states of a run stay after its end. The time is counted while the core runs, so a clock that jumps ends nothing |
| `--quota`, `--reserve` | 10 GiB, 64 MiB | For one run; for the end of all runs on a full disk |
| `--connections` | 2000 | For each address |

## The file for clients

```sh
aviary-core identity /etc/aviary/keys > core-identity.json
```

It has the public halves of the two seal keys and nothing else, in the form that [`go/client`](../../../client/README.md) reads as
`identity_file`. The fingerprint goes to the standard error. A person gives a client the file and the fingerprint by two ways,
or compares the fingerprint with `status.coreFingerprint` of the `ClusterPolicy`.

It writes one line of JSON for each event to the standard error. No key, token or content is in it.

## When it does not start

It says why and ends with 1: a key is missing, is no key, or can be read by others than its owner and group; the volume is
damaged or belongs to another key of the store; the mark cannot be read; a right is missing. It never makes new keys or
an empty volume in place of a damaged one.

It ends with 1 also when another core took over the mark. On `SIGTERM` it takes no new request, gives the ones on their way 20
seconds, writes its mark and ends with 0.

## Runs that nobody ends

Every 5 seconds the program compares its runs with those of the place. A run is over when the operator says so (`run.state` in
`run.json` is `completed`, `failed` or `interrupted`) or when its object is certainly gone. When that has been so for 5 minutes,
and no keeper has said anything for as long, the core closes the log: a `loss` record with the reason `keeper_lost` and a seal
over it. There is no end marker, since nobody saw the end, so a check says `not-ended`. A run that never started gets
`not_started` and loses the files that were sent for it. While anything of the place cannot be read, also
`trusted_since`, no run without an object is ended. When the place lists no run at all and more than one has no end, it takes an
hour: such a place may have been emptied by mistake.

A run that its own keeper says never began is different. That is when `run.json` has `keeper_end` with `log_whole: true`
and the end is `not_started` or `not_supplied` (state `failed`) or `stopped` (state `interrupted`). Its keeper may never have
spoken to the core, so the core first makes the run. After the same 5 minutes it refuses every keeper of the run and writes a
real end marker with the reason, the place's sentence and `closedBy: core`, so the log verifies. A log that has the start is
never closed in this way, and no call of the API leads to it. Every other end that nobody logged keeps the loss and
`not-ended`: what the operator says of its own, a broken log, a keeper that died without a word, an older operator.

## What the chart needs for it

```yaml
kind: Deployment
spec:
  replicas: 1
  strategy: {type: Recreate}              # never two on one volume
  template:
    spec:
      serviceAccountName: aviary-core
      automountServiceAccountToken: true
      terminationGracePeriodSeconds: 60
      securityContext: {runAsNonRoot: true, runAsUser: 10010, runAsGroup: 10010, fsGroup: 10010}
      containers:
        - name: core
          args: [--system-namespace=aviary-system, --result-days=30]
          ports: [{name: records, containerPort: 8445}, {name: calls, containerPort: 8443}, {name: health, containerPort: 8081}]
          startupProbe: {httpGet: {path: /healthz, port: health}, failureThreshold: 60}
          livenessProbe: {httpGet: {path: /healthz, port: health}}
          readinessProbe: {httpGet: {path: /readyz, port: health}}
          securityContext: {readOnlyRootFilesystem: true, allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
          volumeMounts:
            - {name: data, mountPath: /var/lib/aviary}
            - {name: keys, mountPath: /etc/aviary/keys, readOnly: true}
      volumes:
        - {name: data, persistentVolumeClaim: {claimName: aviary-core}}
        - {name: keys, secret: {secretName: aviary-core-keys, defaultMode: 0440}}   # the three names above
```

**Keep a copy of the three keys elsewhere.** Without `store-key` nothing on the volume opens, and new seal keys are a new
fingerprint for every client. `make-keys` prints the fingerprint.

## Tests

```sh
cd go/core && GOWORK=off go test ./cmd/...
```

## Not finished

- `Backup` and `Restore` of [`go/core`](../../README.md) have no command yet.
- It did not run in a pod yet.
