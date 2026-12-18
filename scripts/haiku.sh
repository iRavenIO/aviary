#!/bin/sh
# Asks Haiku to read files or a log and answer in a few lines, so a session or a builder does
# not read long files itself (owner, 18 December 2026; .claude/rules/project.md, "Working
# method"). Read-only: Haiku gets Read, Grep and Glob, nothing else.
#
#   scripts/haiku.sh <answer-file> "<question naming the files>"
#
# The answer goes to <answer-file> and to stdout. `claude` on PATH may be Aviary's shim, which
# starts a run; this script uses the real Claude Code binary.
set -eu
[ $# -eq 2 ] || { echo "usage: scripts/haiku.sh <answer-file> \"<question>\"" >&2; exit 64; }
out=$1
question=$2
bin=${AVIARY_HAIKU_CLAUDE:-$HOME/.local/bin/claude}
[ -x "$bin" ] || { echo "haiku.sh: no Claude Code binary at $bin" >&2; exit 69; }
cd "$(dirname "$0")/.."
# The question goes on stdin: --tools takes a list and would swallow a prompt argument.
printf '%s\n' "Answer in at most 15 lines, facts only, with file:line for each fact. Never print secret values. $question" \
  | "$bin" -p --model haiku --tools "Read,Grep,Glob" >"$out" 2>&1
cat "$out"
