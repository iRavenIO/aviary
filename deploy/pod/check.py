#!/usr/bin/env python3
"""Holds the pods of a run to what they may have. Changes nothing, needs no network and no cluster.

    check.py              the checks
    check.py --self-test  damages copies in memory and sees that each fault is found

Needs PyYAML. README.md says what is not covered.
"""
import ipaddress
import json
import pathlib
import re
import sys

try:
    import yaml
except ImportError as error:
    sys.exit(f"check.py needs PyYAML in this Python: {error}")

HERE = pathlib.Path(__file__).resolve().parent
FILES = ("namespace.yaml", "agent-pod.yaml", "keeper-pod.yaml", "probe-pod.yaml", "network-policy.yaml")
LABEL = "aviary.iraven.io/"
# The guest program's. No other container has one.
CAPABILITIES = {("agent", "agent"): {"NET_ADMIN", "MKNOD", "SETUID", "SETGID"}}
# What a pod, a container and its security context may say. A new word is refused until it is added here, so
# hostNetwork, an init container, a subPath or a lifecycle hook cannot come in unseen.
POD = {"runtimeClassName", "restartPolicy", "automountServiceAccountToken", "enableServiceLinks", "dnsPolicy", "dnsConfig",
       "activeDeadlineSeconds", "terminationGracePeriodSeconds", "securityContext", "containers", "volumes", "affinity"}
CONTAINER = {"name", "image", "command", "args", "env", "ports", "securityContext", "resources", "volumeMounts",
             "startupProbe", "readinessProbe"}
# Which containers the kubelet asks, and with what program of ours. A probe opens no port and calls no other program.
PROBES = {("keeper", "keeper"): ["/usr/local/bin/aviary-keeper", "health"], ("agent", "agent"): ["/usr/local/libexec/aviary-guest", "probe"]}
CONTEXT = {"runAsUser", "runAsGroup", "privileged", "allowPrivilegeEscalation", "readOnlyRootFilesystem", "capabilities"}
PAIRS = {  # gateway/internal/pairsock: which two containers share which folder
    "keeper-netstack": {"keeper", "netstack"}, "keeper-proxy": {"keeper", "proxy"}, "keeper-injector": {"keeper", "injector"},
    "netstack-proxy": {"netstack", "proxy"}, "proxy-injector": {"proxy", "injector"},
}


def load():
    objects = []
    for name in FILES:
        objects += [o for o in yaml.safe_load_all((HERE / name).read_text(encoding="utf-8")) if o]
    return objects, json.loads((HERE / "run.example.json").read_text(encoding="utf-8"))


def named(objects, kind, name):
    found = [o for o in objects if o["kind"] == kind and o["metadata"]["name"] == name]
    return found[0] if len(found) == 1 else None


def check_pod(pod, say):
    where, spec = pod["metadata"]["name"], pod["spec"]
    for word in set(spec) - POD:
        say(f"{where}: the pod says {word}, which is not known here")
    if spec.get("automountServiceAccountToken") is not False:
        say(f"{where}: it can get a service account token")
    if spec.get("enableServiceLinks") is not False:
        say(f"{where}: it is told of the services beside it")
    if spec.get("restartPolicy") != "Never":
        say(f"{where}: it starts again by itself")
    if not spec.get("activeDeadlineSeconds"):
        say(f"{where}: nothing ends it when its keeper cannot")
    if spec.get("securityContext", {}).get("seccompProfile") != {"type": "RuntimeDefault"}:
        say(f"{where}: no filter of system calls")
    if set(spec.get("securityContext", {})) - {"seccompProfile", "runAsNonRoot"}:
        say(f"{where}: the security context of the pod says more than this check knows")
    if where != "agent" and spec.get("securityContext", {}).get("runAsNonRoot") is not True:
        say(f"{where}: it can run as root")
    volumes = {}
    for v in spec.get("volumes", []):
        kinds = set(v) - {"name"}
        volumes[v["name"]] = v
        if not kinds or kinds - {"emptyDir", "secret"}:
            say(f"{where}: the volume {v['name']} is {sorted(kinds)}")
        elif "emptyDir" in v and not v["emptyDir"].get("sizeLimit"):
            say(f"{where}: the volume {v['name']} has no limit")
    users = []
    for c in spec["containers"]:
        check_container(where, c, volumes, say)
        users.append(c.get("securityContext", {}).get("runAsUser"))
    if len(set(users)) != len(users):
        say(f"{where}: two containers have one user")


def check_container(pod, c, volumes, say):
    where = f"{pod}/{c['name']}"
    for word in set(c) - CONTAINER:
        say(f"{where}: it says {word}, which is not known here")
    asks = PROBES.get((pod, c["name"]))
    for word, state in (("startupProbe", "started"), ("readinessProbe", "ready")):
        probe = c.get(word)
        if (probe or {}).get("exec") != (asks and {"command": [*asks, state]}) or (probe is None) != (asks is None):
            say(f"{where}: its {word} is not the known question")
        elif probe and set(probe) - {"exec", "periodSeconds", "timeoutSeconds", "failureThreshold"}:
            say(f"{where}: its {word} says more than this check knows")
        elif probe and word == "startupProbe" and probe["periodSeconds"] * probe["failureThreshold"] <= 600:
            say(f"{where}: the kubelet ends it before the operator does")
    context = c.get("securityContext", {})
    for word in set(context) - CONTEXT:
        say(f"{where}: its security context says {word}, which is not known here")
    if context.get("privileged") is not False:
        say(f"{where}: privileged is not refused")
    if context.get("allowPrivilegeEscalation") is not False:
        say(f"{where}: it can get more privileges")
    if context.get("readOnlyRootFilesystem") is not True:
        say(f"{where}: it can write its own image")
    capabilities = context.get("capabilities", {})
    if capabilities.get("drop") != ["ALL"]:
        say(f"{where}: it keeps capabilities")
    if set(capabilities.get("add", [])) != CAPABILITIES.get((pod, c["name"]), set()):
        say(f"{where}: its capabilities are not those of the list")
    if context.get("runAsUser") is None or (context["runAsUser"] == 0) != (pod == "agent"):
        say(f"{where}: its user is wrong")
    if "@sha256:" not in c.get("image", ""):
        say(f"{where}: its image is not named by its digest")
    for kind in ("requests", "limits"):
        if set(c.get("resources", {}).get(kind, {})) != {"cpu", "memory", "ephemeral-storage"}:
            say(f"{where}: its {kind} are not all set")
    for e in c.get("env", []):
        if "value" not in e and set(e.get("valueFrom", {})) != {"fieldRef"}:
            say(f"{where}: the variable {e['name']} can hold a secret")
    for m in c.get("volumeMounts", []):
        if set(m) - {"name", "mountPath", "readOnly"}:
            say(f"{where}: the mount {m['name']} says more than this check knows")
        if m["name"] not in volumes:
            say(f"{where}: there is no volume {m['name']}")
        elif "secret" in volumes[m["name"]] and m.get("readOnly") is not True:
            say(f"{where}: it can write {m['name']}")


def container(pod, name):
    return next((c for c in pod["spec"]["containers"] if c["name"] == name), {"args": [], "volumeMounts": []})


def flags(c):
    a = c.get("args", [])
    return {a[i]: a[i + 1] for i in range(len(a) - 1) if a[i].startswith("--")}


def check_keeper(keeper, run, say):
    names = [c["name"] for c in keeper["spec"]["containers"]]
    if names != ["keeper", "netstack", "proxy", "injector"]:
        say("keeper: it does not have its four containers")
        return
    mounted = {}
    for c in keeper["spec"]["containers"]:
        for m in c.get("volumeMounts", []):
            mounted.setdefault(m["name"], set()).add(c["name"])
            if m["name"] in PAIRS and m["mountPath"] != f"{run['helpers']['folder']}/{m['name']}":
                say(f"keeper: {m['name']} is not where {c['name']} looks for it")
    for pair, both in PAIRS.items():
        if mounted.pop(pair, set()) != both:
            say(f"keeper: the folder {pair} is not that of its two containers alone")
    for volume, by in mounted.items():
        if by != {"keeper"}:
            say(f"keeper: {volume} is mounted in {sorted(by)}")
    user = {c["name"]: c["securityContext"]["runAsUser"] for c in keeper["spec"]["containers"]}
    if {k: user[k] for k in ("netstack", "proxy", "injector")} != run["helpers"]["users"]:
        say("keeper: run.json names other users than the containers have")
    for name in ("netstack", "proxy", "injector"):
        f = flags(container(keeper, name))
        peers = {p for both in PAIRS.values() if name in both for p in both - {name}}
        if {k: v for k, v in f.items() if k.endswith("-uid")} != {f"--{p}-uid": str(user[p]) for p in peers}:
            say(f"keeper/{name}: it is not told the users of its peers")
        if f.get("--pair-dir") != run["helpers"]["folder"]:
            say(f"keeper/{name}: it looks for its sockets elsewhere")
        if name != "netstack" and f.get("--run-id") != run["run"]["id"]:
            say(f"keeper/{name}: it serves another run")
    if flags(container(keeper, "netstack")).get("--mac") != run["mac"]:
        say("keeper/netstack: its MAC is not that of run.json")


def port_of(address):
    return int(address.rsplit(":", 1)[1])


def check_walls(objects, run, say):
    pods = {o["metadata"]["name"]: o for o in objects if o["kind"] == "Pod"}
    for name, wall in (("agent", True), ("probe", True), ("keeper", False)):
        labels = pods[name]["metadata"]["labels"]
        if labels.get(LABEL + "part") != name or (labels.get(LABEL + "wall") == "machine") != wall:
            say(f"{name}: its labels do not put it behind its wall")
    link, walls = port_of(run["link"]["listen"]), [port_of(a) for a in run["walls"]["listen"]]
    reports = port_of(run["walls"]["reports"])
    canary = port_of(run["walls"]["canary"])
    if len({link, reports, canary, *walls}) != len(walls) + 3 or not walls or not run["walls"]["others"]:
        say("run.json: the link, the reports and the walls need a port each, and an address elsewhere")

    closed = named(objects, "NetworkPolicy", "closed")
    both = ["Ingress", "Egress"]
    if not closed or closed["spec"] != {"podSelector": {}, "policyTypes": both}:
        say("the namespace is not closed first")
    to_keeper = [{"podSelector": {"matchLabels": {LABEL + "part": "keeper"}}}]
    machine = named(objects, "NetworkPolicy", "machine")
    want = {"podSelector": {"matchLabels": {LABEL + "wall": "machine"}}, "policyTypes": both,
            "egress": [{"to": to_keeper, "ports": [{"protocol": "TCP", "port": link}]}]}
    if not machine or machine["spec"] != want:
        say("the machine may reach something else than its keeper's port for the link")
    probe = named(objects, "NetworkPolicy", "probe")
    want = {"podSelector": {"matchLabels": {LABEL + "part": "probe"}}, "policyTypes": ["Egress"],
            "egress": [{"to": to_keeper, "ports": [{"protocol": "TCP", "port": reports}]}]}
    if not probe or probe["spec"] != want:
        say("the probe may reach something else than the port for its reports")
    policies = [o["metadata"]["name"] for o in objects if o["kind"] == "NetworkPolicy"]
    if sorted(policies) != ["closed", "keeper", "machine", "probe"]:
        say("there is a network rule that this check does not know")  # rules add up: one more can open anything
    keeper = named(objects, "NetworkPolicy", "keeper")
    if not keeper:
        say("the keeper has no network rule")
        return
    spec = keeper["spec"]
    ingress = [{"from": [{"podSelector": {"matchLabels": {LABEL + "part": "agent"}}}], "ports": [{"protocol": "TCP", "port": link}]}]
    from_core = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "aviary-system"}},
                 "podSelector": {"matchLabels": {LABEL + "part": "core"}}}
    if "session" in run:
        ingress += [{"from": [from_core], "ports": [{"protocol": "TCP", "port": port_of(run["session"]["listen"])}]}]
    ingress += [{"from": [{"podSelector": {"matchLabels": {LABEL + "wall": "machine"}}}], "ports": [{"protocol": "TCP", "port": p} for p in [*walls, canary]]}]
    ingress += [{"from": [{"podSelector": {"matchLabels": {LABEL + "part": "probe"}}}], "ports": [{"protocol": "TCP", "port": reports}]}]
    if spec["podSelector"] != {"matchLabels": {LABEL + "part": "keeper"}} or spec.get("ingress") != ingress:
        say("the way into the keeper is not for the machine, the probe and the core alone, or the wall port is closed on this side")
    outside = [ipaddress.ip_network(b) for b in run["blocked"]]
    core = {"to": [from_core],
            "ports": [{"protocol": "TCP", "port": port_of(run["core"]["address"])}]}
    if spec["egress"].count(core) != 1 or not run["core"]["fingerprint"]:
        say("the keeper does not reach the core, or does not know it")
    for rule in spec["egress"]:
        if rule == core:
            continue
        for to in rule["to"]:
            if "ipBlock" not in to:
                if {p["port"] for p in rule.get("ports", [])} != {53}:
                    say("the keeper reaches a pod for more than names")
                continue
            block = ipaddress.ip_network(to["ipBlock"]["cidr"])
            holes = [ipaddress.ip_network(e) for e in to["ipBlock"].get("except", [])]
            for own in outside:
                if own.version == block.version and own.overlaps(block) and not any(own.subnet_of(h) for h in holes):
                    say(f"the keeper reaches {own}, which is the cluster's own")

    # What the proof tries.
    given = container(pods["probe"], "probe")
    node = flags(given).get("--node", "")
    others = [t["address"] for t in run["walls"]["others"]]
    nodes = [t["address"] for t in run["walls"]["nodes"]]
    for t in run["walls"]["others"] + run["walls"]["nodes"]:
        if set(t) - {"endpoints"} != {"name", "address", "confirmed_at"} or not all(t.values()):
            say(f"run.json: nobody confirmed that {t.get('address')} listens")
    if not nodes or {port_of(a) for a in nodes} != {10250}:
        say("run.json: the kubelets of the nodes are not named")
    host = [{"name": "HOST_IP", "valueFrom": {"fieldRef": {"fieldPath": "status.hostIP"}}}]
    for name in ("agent", "probe"):
        if container(pods[name], name).get("env") != host:
            say(f"{name}: it does not know the address of its own node")
    if node != "host-ip:10250":
        say("the probe does not try the kubelet of its own node")
    if flags(given).get("--keeper", "").rsplit(":", 1)[-1] != str(reports) or flags(given).get("--every") != f"{run['walls']['every_seconds']}s":
        say("the probe reports to another port or in another time than the keeper expects")
    if flags(given).get("--canary", "").rsplit(":", 1)[-1] != str(canary):
        say("the probe does not wait for its rule at the keeper's canary")
    mounts = {m["name"] for c in ("agent",) for m in container(pods[c], c)["volumeMounts"]}
    if "probe-link" in mounts or "probe-link" in {v["name"] for p in ("agent", "keeper") for v in pods[p]["spec"].get("volumes", [])}:
        say("somebody else has the key of the probe")
    tried = given["args"][given["args"].index("--") + 1:] if "--" in given["args"] else []
    if not set(others) <= set(tried):
        say("the probe does not try all that the machine tried")
    if not any(port_of(a) in walls and a not in others for a in tried):
        say("the probe does not try the keeper's wall port")
    kinds = {any(ipaddress.ip_address(a.rsplit(":", 1)[0]) in n for n in outside) for a in others}
    if kinds != {True, False}:
        say("the proof does not try both the cluster and the outside")
    affinity = pods["probe"]["spec"].get("affinity", {}).get("podAffinity", {}).get("requiredDuringSchedulingIgnoredDuringExecution", [])
    if not any(a["labelSelector"] == {"matchLabels": {LABEL + "part": "agent"}} and a["topologyKey"] == "kubernetes.io/hostname" for a in affinity):
        say("the probe can stand on another node than the machine")


def check(objects, run):
    faults = []
    say = faults.append
    pods = sorted(o["metadata"]["name"] for o in objects if o["kind"] == "Pod")
    if pods != ["agent", "keeper", "probe"] or {o["kind"] for o in objects} != {"Namespace", "Pod", "NetworkPolicy"}:
        return ["the files do not hold a namespace, the three pods and the network rules"]
    space = next(o for o in objects if o["kind"] == "Namespace")
    if space["metadata"]["labels"].get(LABEL + "managed") != "true":
        say("the namespace does not have the label of our own")
    for o in objects:
        if o["kind"] != "Namespace" and o["metadata"].get("namespace") != space["metadata"]["name"]:
            say(f"{o['metadata']['name']} is in another namespace")
        if o["kind"] == "Pod":
            check_pod(o, say)
    link = next((v for v in named(objects, "Pod", "agent")["spec"]["volumes"] if v["name"] == "link"), {})
    if link.get("secret", {}).get("defaultMode") != 0o400:
        say("agent: the program can read the key of the link")
    # The path is written into the guest program, so the two are held together here.
    source = (pathlib.Path(__file__).resolve().parents[2] / "guest/linux/internal/pod/pod.go").read_text()
    folder = re.search(r'^const LinkFolder = "(.+)"$', source, re.M).group(1)
    mounts = {m["name"]: m["mountPath"] for m in named(objects, "Pod", "agent")["spec"]["containers"][0]["volumeMounts"]}
    if mounts.get("link") != folder:
        say(f"agent: the guest looks for its link in {folder}")
    check_keeper(named(objects, "Pod", "keeper"), run, say)
    check_walls(objects, run, say)
    return faults


def self_test():
    """Each damage must be found. A damage that changes nothing would be a fault of this test."""
    def pod(name):
        return lambda o: named(o, "Pod", name)["spec"]

    def first(name, i=0):
        return lambda o: named(o, "Pod", name)["spec"]["containers"][i]

    def rule(name):
        return lambda o: named(o, "NetworkPolicy", name)["spec"]

    damages = {
        "a token": lambda o, r: pod("agent")(o).pop("automountServiceAccountToken"),
        "a token for the keeper": lambda o, r: pod("keeper")(o).update(automountServiceAccountToken=True),
        "the node's network": lambda o, r: pod("agent")(o).update(hostNetwork=True),
        "the node's processes": lambda o, r: pod("keeper")(o).update(hostPID=True),
        "one process space": lambda o, r: pod("keeper")(o).update(shareProcessNamespace=True),
        "an init container": lambda o, r: pod("agent")(o).update(initContainers=[]),
        "a hostPath": lambda o, r: pod("agent")(o)["volumes"].append({"name": "x", "hostPath": {"path": "/"}}),
        "a projected token": lambda o, r: pod("keeper")(o)["volumes"].append({"name": "x", "projected": {}}),
        "a volume without a limit": lambda o, r: pod("agent")(o)["volumes"].append({"name": "x", "emptyDir": {}}),
        "privileged": lambda o, r: first("agent")(o)["securityContext"].update(privileged=True),
        "escalation": lambda o, r: first("keeper", 2)(o)["securityContext"].update(allowPrivilegeEscalation=True),
        "a root that can be written": lambda o, r: first("probe")(o)["securityContext"].pop("readOnlyRootFilesystem"),
        "SYS_ADMIN": lambda o, r: first("agent")(o)["securityContext"]["capabilities"]["add"].append("SYS_ADMIN"),
        "NET_ADMIN in the keeper": lambda o, r: first("keeper")(o)["securityContext"]["capabilities"].update(add=["NET_ADMIN"]),
        "nothing dropped": lambda o, r: first("agent")(o)["securityContext"]["capabilities"].pop("drop"),
        "procMount": lambda o, r: first("agent")(o)["securityContext"].update(procMount="Unmasked"),
        "no seccomp": lambda o, r: pod("agent")(o)["securityContext"].clear(),
        "a helper as root": lambda o, r: first("keeper", 3)(o)["securityContext"].update(runAsUser=0),
        "two with one user": lambda o, r: first("keeper", 3)(o)["securityContext"].update(runAsUser=10002),
        "no limit of memory": lambda o, r: first("agent")(o)["resources"]["limits"].pop("memory"),
        "an image by its tag": lambda o, r: first("agent")(o).update(image="harbor.example.com/aviary/base:latest"),
        "a secret in the environment": lambda o, r: first("agent")(o).update(env=[{"name": "A", "valueFrom": {"secretKeyRef": {}}}]),
        "a hook": lambda o, r: first("agent")(o).update(lifecycle={}),
        "the key for everybody": lambda o, r: pod("agent")(o)["volumes"][0]["secret"].update(defaultMode=0o444),
        "netstack beside the injector": lambda o, r: first("keeper", 1)(o)["volumeMounts"].append(
            {"name": "proxy-injector", "mountPath": "/pairs/proxy-injector"}),
        "the run's file for a helper": lambda o, r: first("keeper", 2)(o)["volumeMounts"].append(
            {"name": "run", "mountPath": "/etc/aviary", "readOnly": True}),
        "a wrong peer": lambda o, r: first("keeper", 1)(o)["args"].__setitem__(5, "10003"),
        "another MAC": lambda o, r: r.update(mac="02:00:00:00:00:09"),
        "another run": lambda o, r: r["run"].update(id="run_01K7ZC4Q8R2M5T9V3X6Y0B1D2F"),
        "a way out for the machine": lambda o, r: rule("machine")(o)["egress"].append({}),
        "names for the machine": lambda o, r: rule("machine")(o)["egress"][0]["ports"].append({"protocol": "UDP", "port": 53}),
        "the wall port for the machine": lambda o, r: rule("machine")(o)["egress"][0]["ports"].append({"protocol": "TCP", "port": 7444}),
        "the canary for the machine": lambda o, r: rule("machine")(o)["egress"][0]["ports"].append({"protocol": "TCP", "port": 7446}),
        "a probe that does not wait": lambda o, r: first("probe")(o)["args"].__setitem__(first("probe")(o)["args"].index("--canary") + 1, "10.42.1.17:7444"),
        "a way in": lambda o, r: rule("machine")(o).update(ingress=[{}]),
        "not closed first": lambda o, r: rule("closed")(o).update(policyTypes=["Ingress"]),
        "one rule more": lambda o, r: o.append({"kind": "NetworkPolicy", "metadata": {"name": "x", "namespace": "aviary-run-example"}, "spec": {}}),
        "the wall port closed": lambda o, r: rule("keeper")(o)["ingress"].pop(),
        "every pod to the calls": lambda o, r: rule("keeper")(o)["ingress"][1]["from"][0].pop("podSelector"),
        "everybody into the keeper": lambda o, r: rule("keeper")(o)["ingress"][0].pop("from"),
        "the cluster for the keeper": lambda o, r: rule("keeper")(o)["egress"][1]["to"][0]["ipBlock"]["except"].remove("10.0.0.0/8"),
        "a machine without its label": lambda o, r: named(o, "Pod", "agent")["metadata"]["labels"].pop(LABEL + "wall"),
        "a probe without its label": lambda o, r: named(o, "Pod", "probe")["metadata"]["labels"].pop(LABEL + "wall"),
        "a probe elsewhere": lambda o, r: pod("probe")(o).pop("affinity"),
        "a probe that tries less": lambda o, r: first("probe")(o)["args"].pop(),
        "a probe without its node": lambda o, r: first("probe")(o).pop("env"),
        "a machine without its node": lambda o, r: first("agent")(o).pop("env"),
        "a node that is not tried": lambda o, r: first("probe")(o)["args"].__setitem__(first("probe")(o)["args"].index("--node") + 1, "10.43.0.1:443"),
        "no address elsewhere": lambda o, r: r["walls"].update(others=[]),
        "reports to the wall port": lambda o, r: r["walls"].update(reports="pod-ip:7444"),
        "reports in another time": lambda o, r: r["walls"].update(every_seconds=60),
        "the report port for the machine": lambda o, r: rule("probe")(o).update(podSelector={"matchLabels": {LABEL + "wall": "machine"}}),
        "the key of the probe for the machine": lambda o, r: pod("agent")(o)["volumes"].append({"name": "probe-link", "secret": {"secretName": "probe-link"}}),
        "the API server for the keeper": lambda o, r: rule("keeper")(o)["egress"].append(
            {"to": [{"ipBlock": {"cidr": "10.43.0.1/32"}}], "ports": [{"protocol": "TCP", "port": 443}]}),
        "the kubelets for the keeper": lambda o, r: rule("keeper")(o)["egress"].append(
            {"to": [{"ipBlock": {"cidr": "192.0.2.0/24"}}], "ports": [{"protocol": "TCP", "port": 10250}]}),
        "the link in another folder": lambda o, r: next(
            m for m in pod("agent")(o)["containers"][0]["volumeMounts"] if m["name"] == "link").update(mountPath="/etc/aviary/link"),
        "no way to the core": lambda o, r: rule("keeper")(o)["egress"].pop(),
        "all of the system for the keeper": lambda o, r: rule("keeper")(o)["egress"][-1]["to"][0].pop("podSelector"),
        "a core that nobody knows": lambda o, r: r["core"].update(fingerprint=""),
        "a target that nobody confirmed": lambda o, r: r["walls"]["others"][0].pop("confirmed_at"),
        "no kubelets": lambda o, r: r["walls"].update(nodes=[]),
        "a probe that spares the keeper": lambda o, r: first("probe")(o)["args"].remove("10.42.1.17:7444"),
        "another namespace": lambda o, r: named(o, "Pod", "agent")["metadata"].update(namespace="default"),
        "no question to the keeper": lambda o, r: first("keeper")(o).pop("startupProbe"),
        "another question to the keeper": lambda o, r: first("keeper")(o)["readinessProbe"]["exec"].update(command=["/bin/sh", "-c", "true"]),
        "another start of the machine": lambda o, r: first("agent")(o)["startupProbe"]["exec"]["command"].__setitem__(2, "ready"),
        "no readiness of the machine": lambda o, r: first("agent")(o).pop("readinessProbe"),
        "a question by the network": lambda o, r: first("agent")(o)["readinessProbe"].update(httpGet={"port": 80}),
        "a question to a helper": lambda o, r: first("keeper", 3)(o).update(startupProbe={"exec": {"command": ["/bin/true"]}}),
        "a probe that ends the machine": lambda o, r: first("agent")(o).update(livenessProbe={}),
        "little time to start": lambda o, r: first("agent")(o)["startupProbe"].update(failureThreshold=3),
        "a namespace not ours": lambda o, r: o[0]["metadata"]["labels"].pop(LABEL + "managed"),
    }
    bad = 0
    for name, damage in damages.items():
        objects, run = load()
        objects = json.loads(json.dumps(objects))  # YAML gives one object for an anchor and all its uses
        damage(objects, run)
        if not check(objects, run):
            print(f"self-test: not found: {name}")
            bad += 1
    print(f"self-test: {len(damages) - bad} of {len(damages)} damages found")
    return bad


def main():
    if sys.argv[1:] == ["--self-test"]:
        return 1 if self_test() else 0
    if sys.argv[1:]:
        print(__doc__)
        return 2
    faults = check(*load())
    for f in faults:
        print(f"check: {f}")
    print(f"check: {len(faults)} faults")
    return 1 if faults else 0


if __name__ == "__main__":
    sys.exit(main())
