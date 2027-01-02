#!/usr/bin/env bash
# Keeps what the pods of the runs say: their namespaces go away with the run. Usage: tests/cluster/logs.sh <folder>
# Runs until somebody ends it.
set -uo pipefail
mkdir -p "$1"
kubectl get events -A --watch -o custom-columns=NS:.metadata.namespace,ON:.involvedObject.name,WHY:.reason,SAYS:.message 2>&1 |
  grep --line-buffered '^aviary-run-' > "$1/events.txt" &
while sleep 1; do
  while read -r ns pod container; do
    file="$1/$ns.$pod.$container.txt"
    [ ! -s "$file" ] || continue
    kubectl -n "$ns" logs -f --timestamps "$pod" -c "$container" > "$file" 2> /dev/null &
  done < <(kubectl get pods -A -l aviary.iraven.io/part -o json |
    jq -r '.items[] | select(.metadata.namespace | startswith("aviary-run-")) | . as $p | .status.containerStatuses[]? | select(.state.running or .state.terminated) | [$p.metadata.namespace, $p.metadata.name, .name] | @tsv')
done
