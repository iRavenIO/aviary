# Changelog

What each version brings for a person who uses Aviary, newest first.

## Next

- **A model gateway.** `run.agent.modelGateway.address` sends the model calls of a run to a server of your own, with a key of that
  server. The run then cannot reach the provider, and it ends with a clear reason when it reaches its ceiling there.
- **Runs on a cluster in the app** (preview). Add a cluster with its place file, choose it in New Run under "Runs on", and follow the run
  in the same window as a run on this Mac. Its terminal, questions, network rules and changes work as they do there. A second shell, the
  agent's browser and containers are not there yet.
- **A live copy of your project folder for a run on a cluster** (preview). `aviary-run create --live <folder>` keeps the folder on your Mac
  and the one of the run the same while both change, with an undo. A file that can start a program on your Mac waits for your OK. See [the guide](docs/live-copy.md).
- **The rules of a cluster change with the first upgrade too.** The first `helm upgrade` after an install kept the old `clusterPolicy` and
  said nothing. Later upgrades were right.

## 0.15.1

- Deleting a run works again while the lock is open. 0.15.0 refused it and showed no password dialog.
- Claude Code at a terminal no longer starts in its own auto mode. Aviary has no such mode, and the gateway refused its calls.
- **Preview of the cluster edition:** a run on a cluster can start Claude Code or Codex from its definition, with a terminal or
  with nobody there, and sign it in with a sealed key. Claude Code gets the same
  settings, guide and hooks as on a Mac, where a project cannot change them. Codex has no place for such settings.
  In a live run `aviary-run attach` is its terminal, `change` changes the allowed hosts, `requests` and `answer` are for the
  hosts that the program asks for, and `control` changes the mode, the model or the effort of Claude Code.
  `aviary-run create --resumes <run>` goes on with the conversation and the files of an ended run of yours.
  A run can sign a commit and sign in over SSH with a key that stays on your Mac (`--sign-with`): `aviary-run line` checks each
  request there and asks you.
  Claude Code and Codex can also use the sign-in that they have on your Mac: it stays there, and `aviary-run line` makes the calls
  to the model. While the Mac is away such a run stands still, and it goes on by itself when `aviary-run line` is back.

## 0.15.0

After this version has opened your data, an older Aviary cannot open it any more.

### On your Mac

- **One lock in the window.** Deleting a run and going on from an older log ask for a password once, not each time. The
  lock stays open for the minutes you set (0 asks each time) and closes with the screen, with sleep or with a click.
- **A key stays out of the machine.** A key you give a run is a placeholder inside it. One SSH key serves the runs, and
  Aviary asks before a run uses a key for the first time.
- **Clearer states.** An interrupted run says why it ended, and a queued one that its image is being built.
- **A subagent in the background** stays in the session panel until it has ended.
- **Straight lines in the terminal.** Frames and lines stand in the same columns as the text.
- The gateway reads requests that a program compressed with gzip, zstd or brotli.

### Policies

- `run.maxModelCalls` ends a run at a number of calls to a model.
- The app asks the server for the rules of your company every 15 minutes.
- Aviary warns about a limit that can make a value looser.
- Of three presets that apply together, the strictest holds, also when two of them cannot be compared.

### On a cluster (experimental)

- A person can give a run a key of their own. Only the gateway of that run opens it.
- The changes of a run are saved every five minutes, so a lost machine costs minutes of work.
- A run can be told to start only once, or not after a time.
- A task can end as "paused" when it waits for a person.
- The countries that a policy closes stay closed there too.

## 0.14.3

If you use a policy with limits, please update.

- A run keeps to the limits of its policy, or it does not start and tells you why.
- When two policies apply together, the stricter settings of a preset profile stay, also when a limit does not allow the
  profile itself.

## 0.14.2

- The first version that GitHub builds from the public code. Its release has an attestation: a signed statement of the
  commit and the workflow that made the file.
- You can sign in to aviary.iraven.io from the app, in Setup or in Settings, Account. It is a preview, the account is
  free, and Aviary works fully without one.
- The browser helper inside the machine no longer asks to send usage statistics to Google or to look for a newer
  version of itself.
- A Keychain that does not answer no longer slows the background service down.

## 0.14.1

The first version with a public download.

- A run that waits for the base image keeps its place. Before, the app gave up after five minutes and the run ended
  as "Interrupted".

## 0.14.0

The first version with public source code.

### What it does

- **An agent in a machine of its own.** Claude Code and Codex run in a virtual machine on your Mac. Each run
  gets a fresh one, and it is deleted at the end. You use the agent in your own terminal or in the app.
- **Review before your files change.** The agent works on a copy of the project. At the end you see each
  changed file, apply what you want and can undo it. The file mode `direct` shares the project folder itself.
- **Network rules.** All traffic goes through a gateway on the Mac. Allow every public host, or only the hosts
  on your list; a request to another host asks you first.
- **Keys stay on the Mac.** The machine gets placeholders, and the gateway puts the real key into a request to
  the host it belongs to.
- **A trace of each run**: prompts, answers, commands, file changes and network requests, in the app and on the
  command line.
- **A sealed local log.** `aviary verify` checks it, and `aviary run export` writes one run to a file.
- **Tasks without a person**: `aviary claude-code run --task "..."` gives one task and returns the answer or a
  patch.
- **Containers and a browser** inside the machine, for projects that need them.
- **Policy files.** An administrator can force, limit or preset the settings of a Mac.
- **An optional account.** Aviary works fully without one. With a server of your own (Odin) you can sign in,
  and its rules hold together with those of the Mac; the stricter value wins.

### Good to know

- It needs a Mac with Apple silicon and macOS 26 or later.
- A new run may reach any public host until you choose an allow list.
- Rules from a server need Odin 0.6.0 or later. Signed in to an older one, no new run starts until you sign out.
- Aviary has no updater. The steps by hand are in [docs/update-and-remove.md](docs/update-and-remove.md).
- Aviary sends no error reports.
- A shell that you open on the Mac from Aviary leaves no record. Only the run in the machine is recorded.
- When two terminals show one run, the size of the text can follow the wrong window.

### Preview

- **Runs on a Kubernetes cluster**, with the Helm chart in [chart/](chart/README.md). It was tried on one test
  cluster. The container images are not published.

### Not yet

- Signing in to aviary.iraven.io from the app comes in a later version.
