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

has() { grep -qaF -- "$2" "$1"; }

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

# The model gateway of the double takes a call only with the key, the id of a run and this ceiling.
GATEWAY=https://models.example.com/huginn
for pair in claude-code:anthropic codex:openai; do
  agent=${pair%:*} slot=${pair#*:}
  through() {
    printf 'Reply. %s' "$1" > prompt.txt
    MODEL_KEY=$KEY timeout 300 ./aviary-run create --place place.json --level container --follow --agent "$agent" --prompt-file prompt.txt \
      --set "run.agent.modelGateway.address=\"$GATEWAY\"" --set run.agent.modelGateway.ceiling=500 --set run.agent.skipPermissions=true \
      --secret "name=model,slot=$slot,choice=gateway-key,env=MODEL_KEY" > "$agent.$1.out" 2> "$agent.$1.err" || return 1
  }
  say "$agent reaches its model through a model gateway, and no provider"
  if ! through SPIKE-TEXT; then # the others would say the same, each after its whole time
    cat "$agent.SPIKE-TEXT.out" "$agent.SPIKE-TEXT.err"
    bad "the run of $agent failed"
    exit 1
  fi
  cat "$agent.SPIKE-TEXT.out" "$agent.SPIKE-TEXT.err"
  has "$agent.SPIKE-TEXT.out" "$ANSWER" || bad "$agent did not show the answer of the gateway"
  through SPIKE-GATEWAY || bad "the run of $agent failed"
  cat "$agent.SPIKE-GATEWAY.out" "$agent.SPIKE-GATEWAY.err"
  grep -qE 'provider=(000|403) other=(000|403)' "$agent.SPIKE-GATEWAY.out" || bad "$agent can reach a provider"
  ./aviary-run verify --place place.json --to "$agent.gateway.log" "$(id "$agent.SPIKE-GATEWAY.err")" > /dev/null || bad "the log of $agent is not good"
  ! has "$agent.gateway.log" "$KEY" || bad "the key is in the log of $agent"
  say "$agent ends at the ceiling of the gateway, with the reason"
  ! through SPIKE-CEILING || bad "$agent went on over its ceiling"
  cat "$agent.SPIKE-CEILING.out" "$agent.SPIKE-CEILING.err"
  has "$agent.SPIKE-CEILING.err" model_gateway_ceiling || bad "the end of $agent does not say why"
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

# A second run goes on with the conversation and the files of the first. What the model is asked tells whether it has both.
mkdir -p before && echo "from the first run" > before/kept.txt && tar -C before -czf before.tar.gz kept.txt
for pair in claude-code:anthropic codex:openai; do
  agent=${pair%:*} slot=${pair#*:}
  say "$agent goes on with an earlier run"
  again() {
    local name=$1 word=$2; shift 2
    printf 'Reply. %s' "$word" > prompt.txt
    MODEL_KEY=$KEY timeout 300 ./aviary-run create --place place.json --level container --follow --agent "$agent" --prompt-file prompt.txt \
      --secret "name=model,slot=$slot,choice=api-key,env=MODEL_KEY" "$@" > "$name.out" 2> "$name.err" || bad "$name ended with a fault"
    cat "$name.out" "$name.err"
  }
  again "$agent.first" SPIKE-TEXT --files before.tar.gz
  first=$(id "$agent.first.err")
  again "$agent.second" SPIKE-AGAIN --resumes "$first" --output /workspace/kept.txt
  grep -qF 'SPIKE-HISTORY known=true' "$agent.second.out" || bad "$agent does not know the conversation before"
  ./aviary-run result --place place.json --to "$agent.second.result" "$(id "$agent.second.err")" > /dev/null || bad "$agent has no result"
  for part in "$agent.second.result"/*outputs*; do tar -xzOf "$part" | grep -qF 'from the first run' || bad "$agent does not have the files of before"; done
  ./aviary-run verify --place place.json --to "$agent.second.log" "$(id "$agent.second.err")" > /dev/null || bad "the log of $agent is not good"
  grep -qF '"via":"state"' "$agent.second.log" || bad "the log does not say that the run goes on"
done

say "nobody goes on from a run that is not there"
printf 'Reply. SPIKE-TEXT' > prompt.txt
if MODEL_KEY=$KEY timeout 300 ./aviary-run create --place place.json --level container --follow --agent codex --prompt-file prompt.txt \
  --resumes run_01ARYZ6S410000000000000000 --secret "name=model,slot=openai,choice=api-key,env=MODEL_KEY" > none.out 2> none.err; then
  bad "it went on"
fi
cat none.out none.err
grep -qF 'there is no saved state of it for you' none.err || bad "it does not say why"

# Claude Code takes the mode without questions from no project file by itself, so the person asks for it in the open case. That
# shows that the task runs when nothing holds the agent.
say "without a rule the server of the hostile project starts, and the agent asks nothing when the person wants that"
hostile open --set run.agent.skipPermissions=true
got open made-by-spike || bad "the agent asked, so the next case shows nothing"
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
