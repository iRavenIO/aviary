# Sift: shorter command output for the agent

An agent reads the whole output of every command it runs, and pays for it in tokens. Most of a
passing test run or an install tells it nothing. Sift shortens such output inside the run's VM before
the agent reads it. It keeps every error line, and it keeps the full text, so the agent can ask for it.

Sift is off until you turn it on. With it off, a run behaves as it did before Sift existed.

## Turn it on

Set `run.context.sift` in the settings of all projects or of one project. It applies to runs that start
afterwards.

| Level | What it does |
|---|---|
| `off` | Nothing. The default |
| `cap` | Cuts only a very long result and says where the rest is |
| `smart` | Also applies the rule for the program that ran, for example one line for 200 passing tests |

An administrator's policy can fix the level.

| Agent | `cap` | `smart` |
|---|---|---|
| Claude Code | yes | yes, for commands that succeed |
| Codex | no | yes, when the run skips permissions and uses Aviary's base image |

A run that cannot have Sift says so once, in its notes. Sift needs a base image built with this version
or later.

How much `smart` saved in the measured tasks:

| Task | Claude Code | Codex |
|---|---|---|
| Running tests | 55% | 80% |
| Building and installing | 20% | 19% |
| Results of middle size (a search, a tree, a commit) | 33% | 22% |
| Very long search results | 0% | 0% |

The numbers are bytes, not tokens, and come from a scripted model server.

## What the agent sees

A shortened output says how many lines are missing and how to get them:

```text
[... 200 lines left out]
```

The last line names the stored output. In the run's shell, or as the agent:

```bash
aviary-sift recall <id>
```

`--from N`, `--lines N`, `--grep PATTERN` and `--bytes A-B` print a part of it. The store is the folder
`~/.cache/aviary-sift` in the VM. It holds the last 200 outputs and goes away with the VM.

## What Sift never does

- It drops no line that looks like an error. A failing test keeps its whole report.
- It does not touch output made for a program: `--json`, `--porcelain`, `-z` and the like.
- It does not shorten what a command reads for the agent (`cat`, `sed`, `git diff`), except for the cap.
- It applies a rule only when that saves at least 20% and 512 bytes. Else the output stays as it is.
- When anything goes wrong, the agent gets the full output.

## Switch it off for one command

```bash
AVIARY_SIFT=0 go test -v ./...
```

## Limits

- Claude Code does not let a hook change the output of a command that failed. A failing test run
  therefore stays long there. In Codex it is shortened.
- Claude Code replaces a result of more than 30,000 characters with a short note of its own. Sift
  answers there only when it can say more in 4 KB. For this reason `cap` changes nothing for a shell
  command in Claude Code 2.1.332.
- For Codex the command is started through `aviary-sift run`. Sift does this only for a plain command it
  has a rule for. It leaves alone every command with a redirect, a pipe, a variable or a wildcard, every
  option that starts another program, and every run in which Codex has command rules of its own.
- For Codex the output arrives when the command ends. After 10 seconds one line names a file in the VM
  that holds the output so far.
