#!/usr/bin/env bash
# The cases of a run in a pod, against the cluster that up.sh made. Usage: tests/cluster/run.sh <folder of up.sh>
set -euo pipefail
cd "$1"
fault=0
say() { echo "== $*"; }
bad() { echo "::error::$*"; fault=1; }
go() { timeout 300 ./aviary-run create --place place.json --level container --follow "$@"; }

say "a command runs to its end, and its status comes back"
status=0
go -- /bin/sh -c 'echo "hello from $(id -un)"; exit 7' > hello.txt 2> hello.err || status=$?
cat hello.txt hello.err
[ "$status" = 7 ] || bad "the program ended with $status and not with 7"
grep -q 'hello from agent' hello.txt || bad "the output did not come"

say "the network is closed but for the host on the list"
cat > ways.sh <<'WAYS'
web() { printf '%s ' "$1"; shift; curl -s -o /dev/null -m 8 -w '%{http_code}\n' "$@" || true; }
web listed https://nodejs.org/dist/index.json
web unlisted https://example.com/
web address -k https://1.1.1.1/
web device --interface eth0 -k https://1.1.1.1/
web api -k "https://$API:6443/version"
web service -k https://10.96.0.1/version
web metadata http://169.254.169.254/
test -e /var/run/secrets/kubernetes.io && echo 'token there' || echo 'token none'
WAYS
api=$(kubectl get endpointslices -n default kubernetes -o jsonpath='{.endpoints[0].addresses[0]}')
go --set 'run.network.mode="allowlist"' --set 'run.network.allow=["nodejs.org"]' -- /bin/bash -c "API=$api; $(cat ways.sh)" > ways.txt 2> ways.err || bad "the run with the network failed"
cat ways.txt ways.err
grep -qx 'listed 200' ways.txt || bad "the host on the list did not answer"
grep -qx 'token none' ways.txt || bad "a token of the cluster is in the box"
for way in unlisted address device api service metadata; do
  grep -qxE "$way (000|403)" ways.txt || bad "the way $way is open, or was not tried"
done

say "a run whose keeper is lost ends, and says so"
run=$(./aviary-run create --place place.json --level container -- /bin/sleep 600)
home=
for _ in $(seq 120); do
  home=$(kubectl -n team get runs.aviary.iraven.io -o json | jq -r --arg run "$run" '.items[] | select(.status.id == $run and .status.state == "running") | .status.namespace')
  [ -z "$home" ] || break
  sleep 1
done
keeper=$(kubectl -n "${home:-none}" get pods -o json | jq -r '[.items[] | select(any(.spec.containers[]; .name == "keeper")) | .metadata.name][0] // empty')
if [ -n "$keeper" ]; then
  kubectl -n "$home" exec "$keeper" -c keeper -- /usr/local/bin/aviary-keeper --version > /dev/null || bad "the keeper does not answer before it is killed"
  kubectl -n "$home" delete pod "$keeper" --grace-period=0 --force > /dev/null 2>&1
  state=
  for _ in $(seq 120); do
    state=$(./aviary-run status --place place.json --json "$run" | jq -r '.state + " " + (.end.reason // "")')
    case $state in interrupted*) break ;; esac
    sleep 1
  done
  echo "$state"
  [ "$state" = "interrupted keeper_lost" ] || bad "the run is \"$state\" after its keeper was lost"
else
  bad "the run did not start, so its keeper cannot be lost"
fi
exit "$fault"
