#!/bin/bash
# Host-side steps of spike 2. Each needs the owner's yes.
#   host-prepare.sh fetch         shallow clone of the test project into the cache (network)
#   host-prepare.sh clone-times   Mac-side clone timings (no network); after run.sh measure,
#                                 which leaves the node_modules sample the "with" case needs
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"

URL="${S2_PROJECT_URL:-https://github.com/eslint/eslint}"
TAG="${S2_PROJECT_TAG:-v9.30.0}"   # to be confirmed by the owner
RUNS="${S2_RUNS:-3}"
NM_SAMPLE="${S2_NM_SAMPLE:-$SHARE/nm-sample}"
CLONE="$HERE/build/s2-clone"

case "${1:-}" in
fetch)
    preflight
    [ -e "$PROJECT" ] && { echo "refusing: $PROJECT exists; remove it to fetch again" >&2; exit 1; }
    mkdir -p "$(dirname "$PROJECT")"
    git clone --depth 1 --branch "$TAG" --single-branch "$URL" "$PROJECT"
    cd "$PROJECT"
    echo "S2MAC project url=$URL tag=$TAG commit=$(git rev-parse HEAD)"
    echo "S2MAC tracked_files=$(git ls-files | wc -l | xargs) files_on_disk=$(find . -type f | wc -l | xargs) files_outside_git=$(find . -path ./.git -prune -o -type f -print | wc -l | xargs)"
    echo "S2MAC size_total=$(du -sh . | cut -f1) size_git=$(du -sh .git | cut -f1)"
    if [ -f package-lock.json ]; then
        echo "S2MAC lockfile=package-lock.json"
    else
        echo "S2MAC lockfile=none; the prepare boot makes one"
    fi
    grep -q '"workspaces"' package.json && echo "S2MAC note: package.json declares workspaces"
    # .npmrc can hold tokens in general; print the setting names only.
    [ -f .npmrc ] && echo "S2MAC .npmrc settings: $(sed -E 's/[[:space:]]*=.*//' .npmrc | grep -v '^[#;]' | tr '\n' ' ')"
    host_state after
    ;;
clone-times)
    preflight
    [ -x "$CLONE" ] || { echo "build/s2-clone missing; run build.sh first" >&2; exit 1; }
    [ -d "$PROJECT/.git" ] || { echo "no test project at $PROJECT" >&2; exit 1; }
    DST="$CACHE/clone-times/dst"
    WITH_NM="$CACHE/clone-times/src-with-node_modules"
    rm -rf "$CACHE/clone-times"
    mkdir -p "$CACHE/clone-times"
    SOURCES=("$PROJECT")
    if [ -d "$NM_SAMPLE" ]; then
        # The project plus the node_modules npm made on the share in the measure boot.
        "$CLONE" whole "$PROJECT" "$WITH_NM" > /dev/null
        "$CLONE" whole "$NM_SAMPLE" "$WITH_NM/node_modules" > /dev/null
        SOURCES+=("$WITH_NM")
    else
        echo "S2MAC note: no node_modules sample at $NM_SAMPLE; only the case without node_modules runs"
    fi
    echo "S2MAC note: the Mac's page cache cannot be dropped without sudo; run 1 may be partly cold, later runs are warm"
    for src in "${SOURCES[@]}"; do
        label=without-node_modules
        [ "$src" = "$WITH_NM" ] && label=with-node_modules
        echo "S2MAC source=$label files=$(find "$src" -type f | wc -l | xargs) entries=$(find "$src" | wc -l | xargs) size=$(du -sh "$src" | cut -f1)"
        for n in $(seq 1 "$RUNS"); do
            rm -rf "$DST"
            echo "S2MAC case=$label method=clonefile-whole run=$n $("$CLONE" whole "$src" "$DST")"
            rm -rf "$DST"
            echo "S2MAC case=$label method=cp-c-R run=$n $("$CLONE" time /bin/cp -c -R "$src" "$DST")"
            rm -rf "$DST"
            echo "S2MAC case=$label method=walk-skip-vm-local run=$n $("$CLONE" walk "$src" "$DST")"
            echo "S2MAC case=$label method=walk-skip-vm-local run=$n result_files=$(find "$DST" -type f | wc -l | xargs)"
        done
        rm -rf "$DST"
    done
    rm -rf "$CACHE/clone-times"
    host_state after
    ;;
*)
    echo "usage: host-prepare.sh fetch|clone-times" >&2
    exit 2
    ;;
esac
