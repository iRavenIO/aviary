# SB-1: which file Codex reads its guide from

Date: 11 December 2026. Plan: `docs/plans/next-version-plan.md`, stage B.

## Result

Codex reads its global instructions from `$CODEX_HOME/AGENTS.md`. `CODEX_HOME` is not set in an
Aviary run, so the file is `~/.codex/AGENTS.md`, which is `/home/agent/.codex/AGENTS.md` in the VM.
If `~/.codex/AGENTS.override.md` exists, Codex reads that file instead. Codex has no global
instructions file under `/etc`. The plan's guess, `/etc/codex/AGENTS.md`, is wrong.

Aviary already writes the Codex notebook copy to this file (`RunMemoryCopy.codexHomePath`, mode
0444). The guide goes into the same file, before the notebook.

## How it was checked

- Codex's own documentation on AGENTS.md: the global scope is the Codex home folder.
- The earlier shared memory work (amendment C72) already relies on this file.

## Not checked

There was no live Codex run. Vault holds no OpenAI key. The ChatGPT sign-in comes with stage F.
The real run of task F5 checks that Codex repeats a line of the guide. That check is in the owner's
test plan.
