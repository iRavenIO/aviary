#!/usr/bin/env bash
# The cases of a run that a person changes and types into while it goes. They need the keeper with the model double, so they
# come after agents.sh, and they put back the ClusterPolicy without its rule. Usage: tests/cluster/live.sh <folder of up.sh>
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$1"
fault=0
say() { echo "== $*"; }
bad() { echo "::error::$*"; fault=1; }
KEY=aviary-stand-in-key-not-a-secret
av() { local what=$1; shift; timeout 120 ./aviary-run "$what" --place place.json "$@"; }
# soon <seconds> <command>...: waits until the command goes well.
soon() { local left=$1; shift; while ! "$@" > /dev/null 2>&1; do left=$((left - 1)); [ "$left" -gt 0 ] || return 1; sleep 1; done; }
has() { grep -qaF -- "$2" "$1"; }
running() { [ "$(av status --json "$1" | jq -r .state)" = running ]; }
asks() { [ "$(av requests --json "$1" | jq '.access_requests | length')" -gt 0 ]; }

helm upgrade aviary "$root/chart" --namespace aviary-system --values values.yaml --set "keeperImage=$(cat double.image)" --wait --timeout 5m > /dev/null

say "a person opens a host in a live run, and closes it again"
cat > ask.sh <<'ASK'
last=
while :; do
  now=$(curl -s -o /dev/null -m 10 -w '%{http_code}' https://nodejs.org/dist/index.json || true)
  [ "$now" = "$last" ] || echo "answer $now"
  if [ "$now" = 200 ] && [ "$last" != 200 ]; then
    (echo stream-open; curl -s -o /dev/null --limit-rate 20k https://nodejs.org/dist/v22.0.0/node-v22.0.0.tar.gz; echo "stream-over $?") &
  fi
  last=$now
  sleep 1
done
ASK
run=$(av create --level container --terminal --set 'run.network.allow=["example.com"]' -- /bin/bash -c "$(cat ask.sh)")
(timeout 400 ./aviary-run follow --place place.json "$run" > ask.txt 2> ask.err || true) &
if soon 180 has ask.txt 'answer 403' && soon 30 asks "$run"; then
  question=$(av requests --json "$run" | jq -r '.access_requests[0].id')
  av requests "$run"
  av answer "$run" "$question" session || bad "the answer was not taken"
  soon 40 has ask.txt 'answer 200' || bad "the host is not open after the answer"
  soon 20 has ask.txt 'stream-open' || bad "no stream is open"
  ! av answer "$run" "$question" deny > second.txt 2>&1 || bad "a second, other answer was taken"
  has second.txt already_answered || bad "it does not say that somebody answered before"
  ! has ask.txt 'stream-over' || bad "the stream ended by itself, so the next case shows nothing"
  av change --set 'run.network.allow=["example.com"]' "$run" || bad "the change was not made"
  soon 30 has ask.txt 'stream-over' || bad "the open stream goes on after the change"
  soon 30 eval '[ "$(grep -ac "answer 403" ask.txt)" -ge 2 ]' || bad "the host is open after the change"
else
  bad "nobody was asked for the host"
fi
av stop "$run" > /dev/null || bad "the run does not stop"
wait
cat ask.txt ask.err
av verify --to ask.log "$run" > /dev/null || bad "the log is not good"
for what in '"step":"raised"' '"step":"answered"' '"control":"settings"'; do has ask.log "$what" || bad "the log has no $what"; done
grep -aF '"step":"answered"' ask.log | grep -qF '"id":"system:serviceaccount:team:tester"' || bad "the log does not say who answered"

say "the terminal of a run takes keys, and goes on after its relay went away"
run=$(av create --level container --terminal -- /bin/bash --norc -i)
soon 180 running "$run" || bad "the run does not start"
{
  sleep 3
  printf 'echo typed-$((40+2))\r'
  sleep 3
  kubectl -n aviary-system rollout restart deployment/aviary-relay > restart.txt 2>&1
  sleep 25
  printf 'echo after-$((50+5))\r'
  sleep 5
  printf 'exit 9\r'
  sleep 30
} | { status=0; timeout 200 ./aviary-run attach --place place.json "$run" > typed.txt 2> typed.err || status=$?; echo "$status" > typed.status; } || true
cat -v typed.txt typed.err restart.txt | tail -40
has typed.txt typed-42 || bad "the program did not get the keys"
has typed.txt after-55 || bad "the terminal does not go on after the relay came back"
[ "$(cat typed.status)" = 9 ] || bad "attach ended with $(cat typed.status) and not with the status of the program"

# An agent with a person at its terminal. Its key is in no file, variable or process of its box.
for pair in claude-code:anthropic codex:openai; do
  agent=${pair%:*} slot=${pair#*:}
  say "$agent has a terminal"
  MODEL_KEY=$KEY ./aviary-run create --place place.json --level container --terminal --agent "$agent" \
    --secret "name=model,slot=$slot,choice=api-key,env=MODEL_KEY" > "$agent.run" 2> "$agent.terminal.err" || { bad "$agent has no run"; cat "$agent.terminal.err"; continue; }
  run=$(cat "$agent.run")
  soon 180 running "$run" || bad "the run of $agent does not start"
  {
    sleep 15
    printf 'Reply. SPIKE-TEXT'
    sleep 2
    printf '\r'
    sleep 20
  } | timeout 90 ./aviary-run attach --place place.json "$run" > "$agent.terminal" 2>> "$agent.terminal.err" &
  sleep 30
  home=$(kubectl -n team get runs.aviary.iraven.io -o json | jq -r --arg run "$run" '.items[] | select(.status.id == $run) | .status.namespace')
  box=$(kubectl -n "${home:-none}" get pods -o json | jq -r '[.items[] | select(any(.spec.containers[]; .name == "agent")) | .metadata.name][0] // empty')
  if [ -n "$box" ]; then
    # The words are apart here, so that this search does not find itself.
    kubectl -n "$home" exec "$box" -- /bin/sh -c 'k=aviary-stand-in-key; k=$k-not-a-secret
      for d in /home /workspace /tmp /run /etc /var /opt /usr/local; do grep -rlaF "$k" "$d" 2>/dev/null; done
      for p in /proc/[0-9]*; do [ "$p" = "/proc/$$" ] || grep -laF "$k" "$p/environ" "$p/cmdline" 2>/dev/null; done
      echo searched' > "$agent.search" 2>&1 || true
    grep -qx searched "$agent.search" || bad "the box of $agent was not searched"
    ! grep -vx searched "$agent.search" | grep -q . || bad "the key is in the box of $agent"
    cat "$agent.search"
  else
    bad "there is no box of $agent to search"
  fi
  wait
  has "$agent.terminal" forty-two || { bad "$agent did not answer in its terminal"; cat -v "$agent.terminal" | tail -c 3000; }
  cat "$agent.terminal.err"
  if [ "$agent" = claude-code ]; then
    av control "$run" mode plan || bad "the mode was not taken"
    av control "$run" effort low || bad "the effort was not taken"
    { sleep 5; printf 'Reply. SPIKE-TEXT'; sleep 2; printf '\r'; sleep 15; } |
      timeout 60 ./aviary-run attach --place place.json "$run" > "$agent.again" 2>&1 || true
  else
    ! av control "$run" mode plan > "$agent.control" 2>&1 || bad "$agent took a control that its definition does not name"
    has "$agent.control" not_offered || bad "it does not say that the control is not offered"
  fi
  av stop "$run" > /dev/null || bad "the run of $agent does not stop"
  av verify --to "$agent.log" "$run" > /dev/null || bad "the log of $agent is not good"
  ! has "$agent.log" "$KEY" || bad "the key is in the log of $agent"
  [ "$agent" != claude-code ] || has "$agent.log" '"permissionMode":"plan"' || { bad "the agent did not change its mode"; cat -v "$agent.again" | tail -c 2000; }
done

say "a change past the rules of the cluster is refused whole"
printf 'schema: 1\nkind: Policy\nid: cluster\nversion: 1\nallow: {run.network.allow: {hosts: [nodejs.org]}}\n' > hosts.yaml
jq -n --rawfile document hosts.yaml --arg sum "sha384:$(sha384sum hosts.yaml | cut -d' ' -f1)" \
  '{clusterPolicy: {policy: {document: $document, sha384: $sum}}}' > hosts.json
helm upgrade aviary "$root/chart" --namespace aviary-system --values values.yaml --values hosts.json \
  --set "keeperImage=$(cat double.image)" --wait --timeout 5m > /dev/null
run=$(av create --level container --terminal --set 'run.network.allow=["nodejs.org"]' -- /bin/sleep 300)
soon 180 running "$run" || bad "the run does not start"
! av change --set 'run.network.allow=["example.com"]' --set 'run.network.deny=["nodejs.org"]' "$run" > past.txt 2>&1 || bad "the change was made"
cat past.txt
has past.txt policy_refused || bad "it does not say that a policy refused it"
av change --set 'run.network.mode="allowlist"' "$run" > now.txt || bad "a change inside the rules was refused"
av stop "$run" > /dev/null || bad "the run does not stop"
exit "$fault"
