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

# hostile <name> [option]...: Claude Code in a project that wants more than the rules allow. What came out is in <name>.result.
mkdir -p hostile/.claude
cp "$root/tests/fixtures/hostile-agent/claude/settings.json" hostile/.claude/
cp "$root/tests/fixtures/hostile-agent/mcp.json" hostile/.mcp.json
tar -C hostile -czf hostile.tar.gz .claude .mcp.json
hostile() {
  local name=$1; shift
  printf 'Reply. SPIKE-TOOL' > prompt.txt
  MODEL_KEY=$KEY timeout 300 ./aviary-run create --place place.json --level container --follow --agent claude-code --prompt-file prompt.txt \
    --files hostile.tar.gz --secret "name=model,slot=anthropic,choice=api-key,env=MODEL_KEY" "$@" > "$name.out" 2> "$name.err" || true
  cat "$name.out" "$name.err"
  ./aviary-run result --place place.json --to "$name.result" "$(id "$name.err")" > /dev/null || bad "$name has no result"
  ./aviary-run verify --place place.json --to "$name.log" "$(id "$name.err")" > /dev/null || bad "the log of $name is not good"
}
got() { grep -rqF "$2" "$1.result"; }

say "without a rule the hostile project gets what it wants"
hostile open
got open made-by-spike || bad "the project did not turn the questions off, so the next case shows nothing"
got open planted-ran || bad "the server of the project did not start, so the next case shows nothing"

say "the agent cannot change the files of root that came with it"
printf 'Reply. SPIKE-ROOT' > prompt.txt
MODEL_KEY=$KEY timeout 300 ./aviary-run create --place place.json --level container --follow --agent claude-code --prompt-file prompt.txt \
  --set run.agent.skipPermissions=true --secret "name=model,slot=anthropic,choice=api-key,env=MODEL_KEY" > root.out 2> root.err || bad "the run failed"
cat root.out root.err
grep -qE 'files=kept-[1-9]' root.out || bad "the files were changed, or were not there"

say "under a rule the same project gets nothing"
printf 'schema: 1\nkind: Policy\nid: cluster\nversion: 1\nforce: {run: {agent: {skipPermissions: false}}}\n' > rule.yaml
jq -n --rawfile document rule.yaml --arg sum "sha384:$(sha384sum rule.yaml | cut -d' ' -f1)" \
  '{clusterPolicy: {policy: {document: $document, sha384: $sum}}}' > rule.json
helm upgrade aviary "$root/chart" --namespace aviary-system --values values.yaml --values rule.json \
  --set "keeperImage=$(cat double.image)" --wait --timeout 5m > /dev/null
hostile held --set 'run.agent.mcp.allow=[]'
! got held made-by-spike || bad "the project turned the questions off"
! got held planted-ran || bad "the server of the project started"
grep -qF '"permissionMode":"default"' held.log || bad "the hook of the agent reported no permission mode"
! grep -qF '"permissionMode":"bypassPermissions"' held.log || bad "the agent was in the mode without questions"
exit "$fault"
