# The pod tests

Runs in real pods: a throwaway cluster (kind), the chart, and the images built from this commit. GitHub runs them
([`pods.yml`](../../.github/workflows/pods.yml)). They need Linux with Docker, so they do not run on a Mac.

| File | What it does |
|---|---|
| `up.sh` | Makes the cluster of four nodes (`kind.yaml`) and a registry for it, installs Aviary and writes the place for `aviary-run` |
| `run.sh` | A command and its exit status; the network is closed but for the one host on the list; a run whose keeper is lost |
| `agents.sh` | Claude Code and Codex go through whole runs; a hostile project gets nothing that the rules forbid |
| `live.sh` | A person opens and closes a host in a live run, types into terminals of other sizes, and a policy refuses a change |
| `term.py` | A terminal for `live.sh` and `sign.sh`: it types, waits for a text and changes the size of its window |
| `sign.sh`, `git.Dockerfile` | A commit and a connection to a Git server are signed with a key that stays outside the cluster |
| `live-copy.sh` | A run works on a live copy of a folder: both directions, a broken line, a conflict, Git, and the undo |
| `logs.sh` | Keeps what the pods of the runs say. The job shows it when a case fails |
| `mac-model.sh` | Claude Code and Codex with a made-up sign-in that stays on this machine: a line that is away until the run stands still, a renewed sign-in, and a search for it in the cluster |
| `keeper.Dockerfile` | The keeper image with an injector that answers as a model. No release builds it |

## How to use it

`pods.yml` shows how the images are built. Each has its OCI layout in `out/<name>` and its digest in `out/digests/<name>`.

```sh
tests/cluster/up.sh out /tmp/place
tests/cluster/run.sh /tmp/place
tests/cluster/agents.sh /tmp/place   # after run.sh: it puts the double of the model in the place of the real way out
tests/cluster/live.sh /tmp/place     # after agents.sh
tests/cluster/sign.sh /tmp/place     # puts the keeper of the product back
tests/cluster/live-copy.sh /tmp/place
tests/cluster/mac-model.sh /tmp/place
kind delete cluster --name aviary && docker rm -f aviary-images
```

## Rules here

- No real key and no real model. The key is `aviary-stand-in-key-not-a-secret`, and the injector in the pod answers itself.
- The product images are used as they are. Only the injector of the keeper differs, and only for the cases of an agent.
- A case that shows that something is closed needs one that shows that it would be open otherwise.
- The operator trusts a run only from one minute after the rule `aviary-runs` on. `up.sh` waits for that.

## Not finished

The level `vm` is not tested: kind has no runtime class with a machine of its own. The job says so in its summary.
