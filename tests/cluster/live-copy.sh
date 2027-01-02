#!/usr/bin/env bash
# The cases of a live copy of a folder. This machine stands for the Mac. Usage: tests/cluster/live-copy.sh <folder of up.sh>
set -euo pipefail
cd "$1"
fault=0
say() { echo "== $*"; }
bad() { echo "::error::$*"; fault=1; }
av() { local what=$1; shift; timeout 120 ./aviary-run "$what" --place place.json "$@"; }
soon() { local left=$1; shift; while ! "$@" > /dev/null 2>&1; do left=$((left - 1)); [ "$left" -gt 0 ] || return 1; sleep 1; done; }
has() { grep -qaF -- "$2" "$1"; }
hold() { ./aviary-run line --place place.json copy.line >> copy.said 2>&1 < /dev/null & line=$!; }
gone() { [ ! -e "$1" ]; }
g() { git -C project -c user.name=A -c user.email=a@example.com "$@"; }

mkdir -p project/web/node_modules outside
echo mine > outside/file
echo one > project/a
echo old > project/old
echo SECRET=made-up > project/.env
echo mac > project/web/node_modules/x.js
echo page > project/web/index.html
git init -q -b main project
g add a old web/index.html && g commit -q -m one
echo 'echo hook' > project/.git/hooks/post-commit
sleep 2

say "a run works on a live copy"
cat > copy-in-box.sh <<'BOX'
set -e
echo "start: $(cat a) $(git status --porcelain | wc -l) $(git log --format=%s)"
[ ! -e .env ] && [ ! -e web/node_modules ] && echo hidden
echo two > a && mkdir -p new/deep && echo b > new/deep/b && chmod 755 new/deep/b && rm old
ln -s ../outside/file out-link
git config core.sshCommand evil && echo evil > .git/hooks/post-checkout
git -c user.name=B -c user.email=b@example.com commit -qam 'from the run'
echo written
until [ "$(cat from-mac 2> /dev/null)" = hello ]; do sleep 0.2; done
echo heard
sleep 10 # the line breaks in this time
echo run > both
until [ -e over ]; do sleep 0.2; done
echo last > last
BOX
run=$(av create --level container --live project --line copy.line -- /bin/bash -c "$(cat copy-in-box.sh)" 2> copy.err) || bad "no run"
cat copy.err
has copy.err 'without a review' || bad "nobody was warned"
(timeout 500 ./aviary-run follow --place place.json "$run" > copy.txt 2>> copy.err || true) &
follows=$!
hold
soon 180 has copy.txt written || bad "the program did not write"
soon 10 test -x project/new/deep/b || bad "its file is not here"
soon 10 gone project/old || bad "its deletion is not here"
[ "$(cat project/a)" = two ] || bad "its change is not here"
soon 15 eval '[ "$(g log -1 --format=%s)" = "from the run" ]' || bad "its commit is not here"
gone project/out-link || bad "a link out of the folder is here"
gone project/.git/hooks/post-checkout || bad "a hook of the run is here"
! has project/.git/config sshCommand || bad "a setting of Git of the run is here"
has project/.git/hooks/post-commit 'echo hook' || bad "the own hook is gone"
echo hello > project/from-mac
soon 15 has copy.txt heard || bad "the run does not have the file from here"

say "the line breaks, both sides change a file, and the person chooses"
kill "$line" && wait "$line" || true
echo mac > project/both
sleep 13
hold
soon 90 eval 'has copy.said "changed here and in the run"' || bad "no word of a conflict"
[ "$(cat project/both)" = mac ] || bad "the own version is gone"
./aviary-run files copy.line || bad "no state of the copy"
[ "$(cat copy.line.files/from-the-run/both)" = run ] || bad "the version of the run is not kept"
./aviary-run files --choose run copy.line both
soon 15 eval '[ "$(cat project/both)" = run ]' || bad "the choice did nothing"
touch project/over
wait "$follows" || true
soon 60 eval '! kill -0 "$line"' || { bad "the line does not end"; kill "$line" || true; }
[ "$(cat project/last 2> /dev/null)" = last ] || bad "the last change is not here"
cat copy.txt copy.said
for what in 'start: one 0 one' hidden heard; do has copy.txt "$what" || bad "the box did not say: $what"; done
[ "$(cat outside/file)" = mine ] || bad "a file outside was changed"

say "the folder again as it was"
./aviary-run files --undo copy.line || bad "no undo"
[ "$(cat project/a) $(cat project/old) $(cat project/both) $(g log -1 --format=%s)" = "one old mac one" ] || bad "it is another one"
gone project/new && gone project/last || bad "what the run made is still here"
[ "$(cat project/.env) $(cat project/web/node_modules/x.js)" = "SECRET=made-up mac" ] || bad "what stays here was touched"
av verify --to copy.log "$run" > /dev/null || bad "the log is not good"
has copy.log '"note":"live-folder"' || bad "the log does not know the copy"
! has copy.log made-up || bad "a secret is in the log"
if [ "$fault" != 0 ]; then ls -la project copy.line.files; cat copy.line.files/status.json copy.err || true; fi
exit "$fault"
