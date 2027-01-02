#!/usr/bin/env bash
# The cases of a signature with an SSH key that stays with the person. Usage: tests/cluster/sign.sh <folder of up.sh>
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
here=$root/tests/cluster
cd "$1"
fault=0
say() { echo "== $*"; }
bad() { echo "::error::$*"; fault=1; }
av() { local what=$1; shift; timeout 120 ./aviary-run "$what" --place place.json "$@"; }
soon() { local left=$1; shift; while ! "$@" > /dev/null 2>&1; do left=$((left - 1)); [ "$left" -gt 0 ] || return 1; sleep 1; done; }
has() { grep -qaF -- "$2" "$1"; }
asks() { [ "$(av requests --json "$1" | jq '[.access_requests[] | select(.kind == "ssh")] | length')" -gt 0 ]; }
host=git.servers.svc.cluster.local

# The key of the person is in an agent of this machine. The server knows its public half.
mkdir -m 700 person
ssh-keygen -q -t ed25519 -N '' -C person -f person/key
mkdir git-server && cp person/key.pub git-server/key.pub
eval "$(ssh-agent)" > /dev/null
trap 'ssh-agent -k > /dev/null' EXIT
ssh-add -q person/key
docker buildx build git-server -f "$here/git.Dockerfile" --platform linux/amd64 --provenance=false --sbom=false --load -t 127.0.0.1:5001/git:test > git-server/build.txt 2>&1 \
  || { tail -20 git-server/build.txt; exit 1; }
docker push -q 127.0.0.1:5001/git:test > /dev/null
kubectl create namespace servers
kubectl -n servers create deployment git --image=aviary-images:5000/git:test --port=22
kubectl -n servers expose deployment git --port=22
kubectl -n servers rollout status deployment/git --timeout=90s
jq -n --arg host "$host" '{clusterPolicy: {guardExceptions: [{host: $host, port: 22, reason: "The Git server of the tests"}]}}' > git.json
helm upgrade aviary "$root/chart" --namespace aviary-system --values values.yaml --values git.json --wait --timeout 5m > /dev/null

say "a run signs a commit and pushes it with a key that stays with the person"
cat > sign-in-box.sh <<'BOX'
set -e
echo "keys: $(ssh-add -L | cut -d' ' -f1)"
git init -q -b main project && cd project
git config user.name A && git config user.email a@example.com
echo one > file && git add file
git commit -q -S -m 'A signed commit'
echo committed
git push -q "ssh://git@$HOST/home/git/project.git" main
echo pushed
git clone -q "ssh://git@$HOST/home/git/project.git" ../again
echo "cloned $(cat ../again/file)"
! ssh-keygen -Y sign -n file -f <(ssh-add -L) file > /dev/null 2>&1 || echo 'signed a file'
echo over
BOX
run=$(av create --level container --set "run.network.allow=[\"$host:22\"]" --env "HOST=$host" --sign-with person/key.pub --line person/line -- /bin/bash -c "$(cat sign-in-box.sh)")
(timeout 400 ./aviary-run follow --place place.json "$run" > sign.txt 2> sign.err || true) &
follows=$!
if soon 180 asks "$run"; then
  av requests "$run"
  sleep 5
  ! has sign.txt committed || bad "a commit was signed without the line"
  # The first answer is for the commit alone, so the connection is asked for. That one holds for the next connection too.
  timeout 200 "$here/term.py" line.txt size:40x200 until:60:'a commit or a tag' 'type:once\r' until:60:"sign in as git at $host" 'type:session\r' end:100 \
    -- ./aviary-run line --place place.json person/line 2> line.err || bad "the line ended with $?"
  cat -v line.txt line.err
  has line.txt 'The name is what the place says' || bad "it does not say that the name was not checked"
  [ "$(grep -ac 'asks to sign' line.txt)" = 2 ] || bad "the person was asked $(grep -ac 'asks to sign' line.txt) times and not twice"
else
  bad "no question for a signature came"
  av stop "$run" > /dev/null || true
fi
wait "$follows"
cat sign.txt sign.err
for what in 'keys: ssh-ed25519' committed pushed 'cloned one' over; do has sign.txt "$what" || bad "the box did not say: $what"; done
if [ "$fault" != 0 ]; then
  kubectl get clusterpolicies.aviary.iraven.io aviary -o jsonpath='{.spec.guardExceptions}'; echo
  kubectl -n servers get service,endpointslices -o wide
  av verify --to sign.log "$run" > /dev/null || true
  grep -a '"kind":"system"\|"kind":"network"\|ssh' sign.log | cut -c1-900 | head -40
fi
! has sign.txt 'signed a file' || bad "something that is no commit was signed"

say "the signature is good for the public key"
server=$(kubectl -n servers get pods -l app=git -o name)
kubectl -n servers exec "$server" -- git --git-dir /home/git/project.git -c safe.directory='*' bundle create - main > project.bundle
git clone -q -b main project.bundle signed
echo "a@example.com $(cat person/key.pub)" > person/allowed
git -C signed -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$PWD/person/allowed" verify-commit HEAD || bad "the signature of the commit is not good"

say "each use is in the log"
av verify --to sign.log "$run" > /dev/null || bad "the log is not good"
for what in '"target":"a commit or a tag"' "\"target\":\"git@$host\"" '"answer":"once"' '"answer":"session"' '"step":"up"'; do has sign.log "$what" || bad "the log has no $what"; done
[ "$(grep -a '"kind":"ssh"' sign.log | grep -ac '"step":"answered"')" = 3 ] || bad "the log does not have three signatures"
exit "$fault"
