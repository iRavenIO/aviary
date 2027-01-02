#!/usr/bin/env bash
# The cases of an agent whose sign-in stays on the Mac. This machine stands for the Mac: it has made-up sign-ins, and makes the
# calls to a stand-in of the providers. Usage: tests/cluster/mac-model.sh <folder of up.sh>
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$1/mac"
cd "$1/mac"
fault=0
say() { echo "== $*"; }
bad() { echo "::error::$*"; fault=1; }
av() { local what=$1; shift; HOME=$PWD/home timeout 120 ../aviary-run "$what" --place ../place.json "$@"; }
soon() { local left=$1; shift; while ! "$@" > /dev/null 2>&1; do left=$((left - 1)); [ "$left" -gt 0 ] || return 1; sleep 1; done; }
has() { grep -qaF -- "$2" "$1"; }

helm upgrade aviary "$root/chart" --namespace aviary-system --values ../values.yaml --wait --timeout 5m > /dev/null

# The sign-ins, as the programs of the two agents keep them. A Mac has the first in its keychain and not in a file.
mkdir -p app home/.claude home/.codex
cp -R "$root/apps/Aviary/Resources/agents" "$root/apps/Aviary/Resources/built-in-rules" app/
jq '(.credentials[].choices[] | select(.id == "claude-code-mac").setup) |= (del(.hostKeychain) | .hostFile = "~/.claude/.credentials.json")' \
  "$root/apps/Aviary/Resources/agents/claude-code.json" > app/agents/claude-code.json
coded() { base64 -w0 | tr '+/' '-_' | tr -d =; }
renew() {
  local mark=$1 claude codex
  claude=sk-ant-oat01-made-up-$mark
  codex=$(printf '{"alg":"none"}' | coded).$(printf '{"exp":%s,"is":"made-up-%s"}' "$(($(date +%s) + 36000))" "$mark" | coded).$(printf 'made-up-%s' "$mark" | coded)
  printf '%s\n' "$claude" "$codex" >> tokens.txt
  jq -n --arg token "$claude" --argjson end "$(($(date +%s) + 36000))000" '{claudeAiOauth: {accessToken: $token, expiresAt: $end}}' > home/.claude/new
  jq -n --arg token "$codex" '{tokens: {access_token: $token, account_id: "made-up-account"}}' > home/.codex/new
  chmod 600 home/.claude/new home/.codex/new
  # The provider knows the new ones before this machine has them, and forgets the old ones.
  printf '%s\n%s made-up-account\n' "$claude" "$codex" > accept.new
  cat accept.new >> accept.txt
  mv home/.claude/new home/.claude/.credentials.json && mv home/.codex/new home/.codex/auth.json
  sleep 1
  mv accept.new accept.txt
}
renewed() { (flock 9; renew "$1") 9> renew.lock; }
renewed first
(cd "$root/gateway" && GOWORK=off CGO_ENABLED=0 go build -o "$OLDPWD/provider" ./internal/standin/provider)
./provider -listen 127.0.0.1:18443 -accept accept.txt -certificate provider.pem > provider.log 2>&1 &
provider=$!
trap 'kill "$provider"' EXIT
soon 20 test -s provider.pem

# line <name>: holds the line of a run until it is over, in the background. Its calls go to the stand-in.
line() {
  HOME=$PWD/home HTTPS_PROXY=http://127.0.0.1:18443 SSL_CERT_FILE=$PWD/provider.pem \
    ../aviary-run line --app app --place ../place.json "$1.line" >> "$1.said" 2>&1 < /dev/null &
}
box() { # the namespace and the name of the pod of a run
  kubectl get runs.aviary.iraven.io -A -o json | jq -r --arg run "$1" '.items[] | select(.status.id == $run) | .status.namespace' | head -1
}

# shellcheck disable=SC2329 # soon calls them
still() { av status "$1" 2> /dev/null | grep -q 'stands still since'; }
# shellcheck disable=SC2329
goes() { ! still "$1"; }
states() { # the states of the processes of the program of a run
  local home pod
  home=$(box "$1")
  pod=$(kubectl -n "$home" get pods -o json | jq -r '[.items[] | select(any(.spec.containers[]; .name == "agent")) | .metadata.name][0]')
  # shellcheck disable=SC2016 # the shell in the pod reads it
  timeout 20 kubectl -n "$home" exec "$pod" -- /bin/sh -c 'for p in /proc/[0-9]*; do
    [ "$(stat -c %u "$p" 2> /dev/null)" != 1000 ] || sed "s/.*) \(.\) .*/\1/" "$p/stat" 2> /dev/null; done'
}
# away <name> <run> <the process of the line>: the line is gone until the run stands still, and for a while longer
away() {
  kill "$3"; wait "$3" || true
  echo "the line of $1 is cut"
  soon 90 still "$2" || { bad "$1 does not stand still without its line"; return; }
  sleep 15
  local all; all=$(states "$2" | sort | uniq -c | tr -s '\n ' ' ')
  echo "the processes of $1:$all"
  case $all in *' T '*) ;; *) bad "$1: no process stands still" ;; esac
  case $all in *' S '* | *' R '* | *' D '*) bad "$1: a process goes on" ;; esac
}

# one <agent> <slot> <choice> <word> <what it shows at the end>
one() {
  local agent=$1 word=$4 want=$5 name=$1.$4 run home pod first status=0
  printf 'Reply. %s' "$word" > "$name.prompt"
  if ! run=$(av create --app app --level container --set run.agent.skipPermissions=true --agent "$agent" --prompt-file "$name.prompt" --secret "name=model,slot=$2,choice=$3" --line "$name.line" 2> "$name.made"); then
    cat "$name.made"; bad "$name was not made"; return
  fi
  cat "$name.made"
  has "$name.made" 'pays for the calls of this run' || bad "$name: nobody said which sign-in pays"
  (timeout 900 ../aviary-run follow --place ../place.json "$run" > "$name.out" 2> "$name.err") &
  local follows=$!
  line "$name"; first=$!
  if [ "$word" = SPIKE-SLOW ]; then
    soon 240 has "$name.said" 'the line stands' || bad "$name has no line"
    soon 240 asked "$agent" slow || bad "$name: no slow call came"
    sleep 5
  else
    soon 240 asked "$agent" '[a-z_]*_\(use\|call\)' || bad "$name: the command did not begin"
    home=$(box "$run")
    pod=$(kubectl -n "$home" get pods -o json | jq -r '[.items[] | select(any(.spec.containers[]; .name == "agent")) | .metadata.name][0]')
    kubectl -n "$home" exec "$pod" -- /bin/sh -c 'cat /proc/[0-9]*/environ /proc/[0-9]*/cmdline; cat /home/*/.codex/* /home/*/.claude/* /home/*/.claude.json /etc/claude-code/* 2>/dev/null' > "$name.box" 2> /dev/null || true
    # The sign of it is the command that the agent runs: not every process lets others read its environment.
    has "$name.box" 'echo slept' || bad "$name: the box was not read"
    echo "the sign-ins are renewed"
    renewed "$agent"
  fi
  away "$name" "$run" "$first"
  line "$name"; first=$!
  soon 60 goes "$run" || bad "$name does not go on with its line"
  wait "$follows" || status=$?
  cat "$name.out" "$name.err" "$name.said"
  [ "$status" = 0 ] || bad "$name ended with $status"
  has "$name.out" "$want" || bad "$name did not show $want"
  av verify --to "$name.log" "$run" > /dev/null || bad "the log of $name is not good"
  wait "$first" || bad "the line of $name ended with $?"
}
# shellcheck disable=SC2329 # soon calls it
asked() { grep -qa "\"host\":\"$(hostOf "$1")\",\"path\":\"[^\"]*\",\"answer\":\"$2\"" provider.log; }
hostOf() { case $1 in codex) echo chatgpt.com ;; *) echo api.anthropic.com ;; esac; }

say "two agents, each with a line that is cut until the run stands still, and with a sign-in that is renewed in a run"
for case in "slow SPIKE-SLOW forty-two" "sleep SPIKE-SLEEP SPIKE-DONE"; do
  read -r name word want <<< "$case"
  for what in "claude-code anthropic claude-code-mac" "codex openai-chatgpt chatgpt-mac"; do
    read -r agent slot choice <<< "$what"
    # One after the other: two at once take so much that the cluster itself stops answering.
    one "$agent" "$slot" "$choice" "$word" "$want" > "$agent.$name.txt" 2>&1 || echo "::error::$agent.$name stopped" >> "$agent.$name.txt"
  done
done
cat ./*.slow.txt ./*.sleep.txt
! grep -q '^::error::' ./*.slow.txt ./*.sleep.txt || fault=1

say "a cut answer is two calls in the record"
for agent in claude-code codex; do
  n=$(grep -a "\"$(hostOf "$agent")\"" "$agent.SPIKE-SLOW.log" | grep -ac '"method":"POST"' || true)
  echo "$agent: $n records of its model"
  [ "$n" -ge 2 ] || bad "the log of $agent does not have both calls"
done

say "no part of a sign-in is in the box, the logs, the records or what the pods said"
while read -r token; do
  for file in ./*.log ./*.out ./*.err ./*.said ./*.box ./*.made; do
    [ "$file" = ./provider.log ] || ! grep -qaF -e "$token" -e "${token##*.}" "$file" || bad "$file has a part of a sign-in"
  done
  ! grep -rqaF -e "$token" "${RUNNER_TEMP:-/nowhere}/said" 2> /dev/null || bad "a pod said a sign-in"
done < tokens.txt
cat provider.log | grep -a '"asked":"request"' | tail -40
exit "$fault"
