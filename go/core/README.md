# core

The part of Aviary on a cluster that keeps the log and the files of all runs. A run's keeper sends it what
happened; the core writes it, seals it and confirms it.

## What is here

| Path | Content |
|---|---|
| [`SPEC.md`](SPEC.md) | The wire between a keeper and the core |
| [`intake/`](intake/README.md) | Both ends of that wire |
| [`session/`](session/README.md) | The connection to a core, in which both ends prove a key |
| [`cluster/`](cluster/README.md) | What the core reads and writes outside of its volume: mark, keepers, accesses |
| [`runapi/`](runapi/README.md) | What clients ask the core: events, result, check, export, removal |
| [`front/`](front/README.md) | Makes a run with the Kubernetes rights of the person at the client |
| [`cmd/`](cmd/README.md) | The program |
| [`internal/`](internal/README.md) | Helpers of the tests |
| [`runkey/`](runkey/README.md) | The core's signature on a run's keys, and the fingerprint that a client pins |
| [`crypt/`](crypt/README.md) | All the encryption of the store |
| `core.go` | `Open` and `Close`: who this core is, and the change to a new sender |
| `steps.go` | Keepers, their numbers, their items, and what is known after a stop |
| `state.go` | The core's own database, and the guard around the log: marks before each seal, parts of records |
| `objects.go` | Bodies, results, states and uploads |
| `results.go` | `RemoveResults`: the results of an ended run go at once, by the word of its creator |
| `expire.go` | How long results, states and uploads stay after the end of a run |
| `space.go` | The quota of a run, the full disk, the reserve |
| `turns.go` | One request with items of a run at a time, and the pace of the heartbeats |
| `starts.go` | A run starts once: the number of its start, and the time until which it may begin |
| `origin.go` | Who made a run and when, as the place outside says |
| `marks.go`, `keys.go` | The mark and the keys, each behind an interface, with a form in files |
| `runs.go` | For the program around it: quota, interrupt, delete |
| `read.go` | For whoever shows runs: what is known, pages of records, the check, news of a change |
| `export.go` | The file of a run, written to the disk first |
| `purge.go` | What a deletion took also leaves the write-ahead logs |
| `backup.go` | `Backup` and `Restore` |

## How to use it

```go
keys := core.FileKeys("/etc/aviary/keys") // a mounted Secret
c, err := core.Open(ctx, core.Options{Dir: "/var/lib/aviary", Keys: keys, StoreKey: keys, Marks: marks})
if err != nil {
	return err
}
defer c.Close()
fingerprint := c.Identity().Fingerprint() // into the status of the ClusterPolicy
prover, err := session.NewProver(c.Identity(), c.SignSession, nil)
if err != nil {
	return err
}
server := intake.NewServer(c, prover, keepers, nil) // keepers finds the keeper that has a key
go server.ServeTLS(listener, "", "")
<-c.Stopped() // another core took over: end the program
```

## The volume

| Path | Content | Encrypted |
|---|---|---|
| `senders/<id>/log.db` | The log of each sender; only the newest is written | **No** |
| `core.db` | Keepers, steps, quotas, wrapped keys, the list of objects | Names and keys |
| `objects/` | One file for each object, with an id by chance as its name | Yes |
| `reserve`, `lock` | Space held back; one core at a time | |

The seal keys, the key of the store and the mark are never on the volume.

## Rules here

- **Nothing is confirmed that the disk does not have, and nothing is written twice.** Before each transaction of the
  log the core writes a step: these items, and the newest `seq` before them. After a stop the log itself says whether
  the transaction was kept. So every write to a run comes after `settle`, under the one lock `mu`.
- **A spool belongs to a number.** A keeper with a new spool would count from 1 again, and its items would look
  like old ones. It is refused and needs a new number.
- **The core writes the `loss` between two keepers itself**, so that no keeper can forget it.
- **A seal needs the mark.** `logTx.AddSeal` refuses one when the log does not have the newest sealed head. The log then
  goes on without seals and says why.
- **The mark has a MAC**, HMAC-SHA-384 with a key that HKDF makes from the key of the store. Without the right one the core
  does not start.
- **The seal keys are the ones of the volume.** Their fingerprint stands in `core.db`, wrapped with the key of the store.
  Others are refused, unless `Options.NewSealKeys` names their fingerprint.
- **When the volume is older than the mark, the core becomes a new sender.** So it does after `Restore`, always, since
  the old one may still live. The first entry of the new log (`restore-accepted`) names the old sender. Runs that
  were live are of the old sender and cannot go on. Two cores with one mark: the one that wrote it last stays, and
  the other one stops at its next seal or within a minute.
- **A keeper that has more confirmed than the core has** shows a loss that the mark does not. Its run is refused.
  The core does not change its sender on the word of one keeper.
- **When a restore is noticed.** At the start, when the volume is older than the mark: an earlier start, or a sealed head of a
  live run or of the installation log that the volume does not have. While it runs, when a keeper has more confirmed, or a
  second keeper comes to a run that is not there. **Not noticed at once:** a volume of the same start that lacks only records
  that no seal covers, of a run whose keeper does not come back; and a volume and a mark that were put back together.
  Then only somebody who holds a later seal can tell.
- **No run holds another.** `mu` is free between two steps of a batch, and an export is read from a file of its own, encrypted,
  without a name, with a limit on number and time.
- **A deletion reaches the files.** The databases overwrite what they delete, and the write-ahead logs are emptied after it.
  A reader can delay that; it is then tried again. What a disk or a snapshot keeps below is out of reach.
- **The tombstone names nobody.** It goes into the exports of other runs, so it has a digest over who, why and 32 random bytes;
  the text itself stands encrypted in `core.db`.
- **A name from a client is only in the encrypted list.** Files have ids that the core made.
- The quota counts everything that a run brings to the disk, whole blocks for bodies and files. A run over it is
  cut off until `RaiseQuota`, which writes who did it. Leaving bodies out and going on is not
  built.
- When the disk is full, every run is cut off and the reserve is given free for what the spools still hold.
- No error of the store reaches a keeper with its text, and no key or content goes to the log for people.

**What the encryption is for.** It guards a copied volume and a copied backup, and nothing more: the key is a
Secret of the same cluster. Who can write the volume cannot read or change an object, or give it another name or
run. He can put back an older state of one object together with its row; no seal covers that. A result and a state
stand with their digest in a record of the log, so there the older one shows. **The log is in clear:** hosts, paths and summaries
can be read in a copied volume.

## Backup and restore

`Backup` writes a new folder while the core works. The databases are encrypted in it, the log too. `Restore` takes the
folder and the key of the store, and makes a volume in an empty folder. The key of the store and the seal keys
are **not** in a backup. Keep them elsewhere: without the key of the store a backup is worth nothing.

A backup needs room for a second copy of the largest database for a moment. It is refused when less than twice the
reserve would be left.

## Depends on / used by

- [`go/record`](../record/README.md) and [`go/recordsqlite`](../recordsqlite/README.md), from the tree beside it, and the
  SQLite driver that the latter uses. `go/record` needs Go 1.27, so this module does too.
- [`go/run`](../run/README.md), for the types and the error codes of the run API. A test uses [`go/client`](../client/README.md).
- [`cmd/aviary-core`](cmd/aviary-core/README.md) is the program. The chart installs it; its image is not published yet.

## Tests

```sh
cd go/core
GOWORK=off go test ./...
```

They end other processes in the middle of their work, change and exchange files and rows of the store, and start a
restored core beside the living one.

## Not finished

- **`log.db` is not encrypted.** Its records name hosts and paths. SQLite in pure Go has no encryption of its own.
- A run of an older sender can be read and exported. It cannot be deleted from the older log.
- Changing the key of the store. After a change of the seal keys (`--new-seal-keys`) nothing tells a client that the new ones
  are good: he has to get the new fingerprint, and he needs the old one for the seals made before.
- One transaction at a time for all runs. On an Apple laptop a batch of 100 events takes about 24 ms. Not measured on a
  cluster's disk.
- A real loss of power, a real full disk and a real volume of a cluster are not tested.
