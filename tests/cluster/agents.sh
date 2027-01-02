#!/usr/bin/env bash
# The cases of an agent in a pod. They put the keeper with the model double in place of the real one, so they come after
# run.sh. Usage: tests/cluster/agents.sh <folder of up.sh>
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$1"
fault=0
say() { echo "== $*"; }
bad() { echo "::error::$*"; fault=1; }
# The same key as the scenarios on the Mac. The double refuses every other one.
KEY=aviary-stand-in-key-not-a-secret
ANSWER='SPIKE-ANSWER forty-two'

helm upgrade aviary "$root/chart" --namespace aviary-system --values values.yaml --set "keeperImage=$(cat double.image)" --wait --timeout 5m > /dev/null

# task <agent> <slot> <word>: one run with nobody there. Leaves <agent>.<word>.out and .err and prints the run's id.
task() {
  printf 'Reply. %s' "$3" > prompt.txt
  MODEL_KEY=$KEY timeout 300 ./aviary-run create --place place.json --level container --follow --agent "$1" --prompt-file prompt.txt \
    --secret "name=model,slot=$2,choice=api-key,env=MODEL_KEY" > "$1.$3.out" 2> "$1.$3.err"
}
id() { sed -n 's/.*run \(run_[0-9A-Z]*\) was created.*/\1/p' "$1" | head -1; }

for pair in claude-code:anthropic codex:openai; do
  agent=${pair%:*} slot=${pair#*:}
  for word in SPIKE-TEXT SPIKE-TOOL; do
    say "$agent goes through a whole run with nobody there: $word"
    status=0
    task "$agent" "$slot" "$word" || status=$?
    cat "$agent.$word.out" "$agent.$word.err"
    [ "$status" = 0 ] || bad "$agent ended with $status"
    run=$(id "$agent.$word.err")
    [ -n "$run" ] || { bad "$agent has no run"; continue; }
    ./aviary-run verify --place place.json --to "$agent.$word.log" "$run" || bad "the log of $agent is not good"
    ! grep -qF "$KEY" "$agent.$word.log" "$agent.$word.out" || bad "the key is in the log or the output of $agent"
  done
  grep -qF "$ANSWER" "$agent.SPIKE-TEXT.out" || bad "$agent did not show the answer of the model"
done
exit "$fault"
