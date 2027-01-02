#!/usr/bin/env bash
# Makes a throwaway cluster with kind, installs Aviary into it, and writes the place file of a client.
#
#   tests/cluster/up.sh <images> <folder>
#
# <images> has an OCI folder for base, agents, system, keeper and double (keeper.Dockerfile), and digests/.
# <folder> is new. It gets place.json and the program aviary-run. Needs docker, kind, kubectl, helm, skopeo and Go.
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: up.sh <images> <folder>" >&2; exit 2; }
root=$(cd "$(dirname "$0")/../.." && pwd)
images=$(cd "$1" && pwd)
mkdir "$2"
to=$(cd "$2" && pwd)
NODE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
REGISTRY=docker.io/library/registry:3@sha256:b16f50434f3fc0f545c4b340b166b0d80f229c027859729bff1407396d006586

for program in core/cmd/aviary-core client/cmd/aviary-run; do
  (cd "$root/go/${program%%/*}" && GOWORK=off go build -o "$to/" "./${program#*/}")
done

kind create cluster --name aviary --image "$NODE" --config "$root/tests/cluster/kind.yaml" --wait 120s
# A registry of this machine alone: a pod names its image by digest, and only a registry can answer that.
docker run -d --name aviary-images --network kind -p 127.0.0.1:5001:5000 "$REGISTRY" > /dev/null
for node in $(kind get nodes --name aviary); do
  docker exec -i "$node" sh -c 'mkdir -p /etc/containerd/certs.d/aviary-images:5000 && cat > /etc/containerd/certs.d/aviary-images:5000/hosts.toml' \
    <<< '[host."http://aviary-images:5000"]'
done
at() { echo "aviary-images:5000/aviary-$1@$(cat "$images/digests/$1")"; }
for name in system keeper base agents double; do
  skopeo copy -q --preserve-digests --dest-tls-verify=false "oci:$images/$name" "docker://127.0.0.1:5001/aviary-$name:test"
done

nodes=$(docker network inspect kind | jq -c '[.[0].IPAM.Config[].Subnet | select(contains(":") | not)]')
api=$(kubectl get endpointslices -n default kubernetes -o jsonpath='{.endpoints[0].addresses[0]}')
mkdir -m 700 "$to/core-keys"
"$to/aviary-core" make-keys "$to/core-keys"
"$to/aviary-core" identity "$to/core-keys" > "$to/core.json"
kubectl create namespace aviary-system
kubectl create namespace team
kubectl -n aviary-system create secret generic aviary-core-keys --from-file="$to/core-keys"
kubectl -n team create serviceaccount tester
cat > "$to/values.yaml" <<VALUES
image: $(at system)
keeperImage: $(at keeper)
network:
  clusterRanges: $(jq -c '. + ["10.244.0.0/16", "10.96.0.0/16"]' <<< "$nodes")
  apiServer: {ranges: ["$api/32"], ports: [6443]}
relay: {clientRanges: $(jq -c '. + ["10.244.0.0/16"]' <<< "$nodes")}
core: {volume: {size: 1Gi}}
clusterPolicy:
  outsideTarget: "1.1.1.1:443"
  levels: [{name: container}]
  secrets: sealed
  images:
    - {name: base, reference: "$(at base)", for: [command]}
    - {name: agents, reference: "$(at agents)", for: [claude-code, codex]}
clients: [{kind: ServiceAccount, name: tester, namespace: team}]
VALUES
at double > "$to/double.image"
helm install aviary "$root/chart" --namespace aviary-system --values "$to/values.yaml" --wait --timeout 5m
kubectl apply -f - <<'RIGHTS'
kind: Role
apiVersion: rbac.authorization.k8s.io/v1
metadata: {name: aviary-runs, namespace: team}
rules:
  - {apiGroups: [aviary.iraven.io], resources: [runs], verbs: [create, get, list, watch, patch, delete, use]}
  - {apiGroups: [aviary.iraven.io], resources: [runaccesses], verbs: [create, get, list, delete]}
---
kind: RoleBinding
apiVersion: rbac.authorization.k8s.io/v1
metadata: {name: aviary-runs, namespace: team}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: aviary-runs}
subjects: [{kind: ServiceAccount, name: tester, namespace: team}]
RIGHTS

(umask 077; kubectl -n team create token tester --duration=2h > "$to/token")
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$to/ca.pem"
server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
"$to/aviary-run" key --to "$to/key.pem" > /dev/null
for _ in $(seq 60); do
  print=$(kubectl get clusterpolicies.aviary.iraven.io aviary -o jsonpath='{.status.coreFingerprint}')
  [ -z "$print" ] || break
  sleep 2
done
[ -n "$print" ] || { echo "the core shows no fingerprint" >&2; exit 1; }
jq -n --arg api "$server" --arg print "$print" '{api: $api, namespace: "team", relay: ($api + "/api/v1/namespaces/aviary-system/services/relay:session/proxy"),
  ca_file: "ca.pem", token_file: "token", key_file: "key.pem", fingerprint: $print, identity_file: "core.json",
  created_by: "system:serviceaccount:team:tester"}' > "$to/place.json"
# The operator trusts nothing that is older than one minute after the rule aviary-runs.
rule=$(kubectl get validatingadmissionpolicybindings aviary-runs -o jsonpath='{.metadata.creationTimestamp}')
left=$(($(date -d "$rule" +%s) + 62 - $(date +%s)))
[ "$left" -le 0 ] || sleep "$left"
echo "Aviary is there; the place is $to/place.json"
