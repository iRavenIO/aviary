package charttest

import (
	"fmt"
	"strings"
	"testing"

	"k8s.io/apiserver/pkg/admission/plugin/policy/validating"

	"github.com/iRavenIO/aviary/go/operator/internal/admitted"
)

func req(user, op, resource, sub, namespace, name, object string) admitted.Request {
	return admitted.Request{User: user, Op: op, Resource: resource, Sub: sub, Namespace: namespace, Name: name, Object: object}
}

func expect(t *testing.T, plugin *validating.Plugin, name string, r admitted.Request, says string) {
	t.Helper()
	err := r.Send(t, plugin)
	switch {
	case says == "" && err != nil:
		t.Errorf("%s: refused: %v", name, err)
	case says != "" && (err == nil || !strings.Contains(err.Error(), says)):
		t.Errorf("%s: wanted a refusal with %q, got %v", name, says, err)
	}
}

const plain = "spec: {createdBy: ann, program: {kind: command, argv: [a]}, interaction: none, life: task}"

func TestWhoCreatedARun(t *testing.T) {
	p := admitted.Server(t, admitted.Rights{"ann get secrets team/hers": true})
	forged := strings.Replace(plain, "createdBy: ann", "createdBy: bob", 1)
	expect(t, p, "own name", req("ann", "CREATE", "runs", "", "team", "r", plain), "")
	expect(t, p, "other name", req("ann", "CREATE", "runs", "", "team", "r", forged), "not the name of the caller")
	expect(t, p, "no name", req("ann", "CREATE", "runs", "", "team", "r", "spec: {}"), "aviary-runs")
	expect(t, p, "the words the operator looks for", req(admitted.Operator, "CREATE", "runs", "", "aviary-system", "self-test", plain), "ValidatingAdmissionPolicy 'aviary-runs'")
	expect(t, p, "own status", req("ann", "UPDATE", "runs", "status", "team", "r", plain), "Only the operator")
	expect(t, p, "own fingerprint", req("ann", "UPDATE", "clusterpolicies", "status", "", "aviary", "status: {}"), "Only the operator")
	expect(t, p, "status by the operator", req(admitted.Operator, "UPDATE", "runs", "status", "team", "r", plain), "")
	expect(t, p, "finalizer by the operator", req(admitted.Operator, "UPDATE", "runs", "", "team", "r", plain), "")

	input := func(name string) string {
		return strings.Replace(plain, "life: task}", "life: task, inputs: {prompt: {kubernetesSecret: {name: "+name+", key: k}}}}", 1)
	}
	expect(t, p, "own secret", req("ann", "CREATE", "runs", "", "team", "r", input("hers")), "")
	expect(t, p, "secret of others", req("ann", "CREATE", "runs", "", "team", "r", input("his")), "no right to read a Secret")
	expect(t, p, "own secret for a clone", req("ann", "CREATE", "runs", "", "team", "r", strings.Replace(input("hers"), "prompt", "files", 1)), "")
	expect(t, p, "clone with a secret of others", req("ann", "CREATE", "runs", "", "team", "r", strings.Replace(input("his"), "prompt", "files", 1)), "no right to read a Secret")
	expect(t, p, "environment of others", req("ann", "CREATE", "runs", "", "team", "r", strings.Replace(input("his"), "prompt", "environment", 1)), "no right to read a Secret")
}

// TestEverySecretIsAsked puts the one forbidden Secret into each place, among as many as may be named. It
// also shows that the most expensive Run stays below what an API server spends on a policy.
func TestEverySecretIsAsked(t *testing.T) {
	p := admitted.Server(t, admitted.Rights{"ann get secrets team/hers": true})
	with := func(count, bad int) string {
		var list []string
		for i := range 32 {
			source := ""
			if i >= 32-count {
				name := "hers"
				if i == 32-count+bad {
					name = "his"
				}
				source = ", source: {kubernetesSecret: {name: " + name + ", key: k}}"
			}
			list = append(list, fmt.Sprintf("{name: s%d, use: {slot: a, choice: b}%s}", i, source))
		}
		return strings.Replace(plain, "life: task}", "life: task, secrets: ["+strings.Join(list, ", ")+"]}", 1)
	}
	expect(t, p, "sixteen", req("ann", "CREATE", "runs", "", "team", "r", with(16, -1)), "")
	expect(t, p, "seventeen", req("ann", "CREATE", "runs", "", "team", "r", with(17, -1)), "at most 16")
	for bad := range 16 {
		expect(t, p, fmt.Sprint("place ", bad), req("ann", "CREATE", "runs", "", "team", "r", with(16, bad)), "no right to read a Secret")
	}
}

func TestAccess(t *testing.T) {
	p := admitted.Server(t, admitted.Rights{
		"ann use runs team/r": true, "bob deleterecords runs team/r": true, "ann deleterecords runs aviary-system/": true,
	})
	access := func(by, role, target string) string {
		return "spec: {createdBy: " + by + ", role: " + role + ", validMinutes: 5, " + target + "}"
	}
	run, ended := "run: {name: r, uid: x}", "endedRun: run_x"
	for name, c := range map[string]struct {
		user, namespace, object, says string
	}{
		"use":                 {"ann", "team", access("ann", "use", run), ""},
		"use without right":   {"bob", "team", access("bob", "use", run), "right `use`"},
		"use of another run":  {"ann", "team", access("ann", "use", "run: {name: other, uid: x}"), "right `use`"},
		"other name":          {"ann", "team", access("bob", "use", run), "not the name of the caller"},
		"delete":              {"bob", "team", access("bob", "delete", run), ""},
		"delete, only use":    {"ann", "team", access("ann", "delete", run), "right `deleterecords`"},
		"ended":               {"cat", "aviary-system", access("cat", "use", ended), ""},
		"ended, wrong place":  {"cat", "team", access("cat", "use", ended), "lies in aviary-system"},
		"ended, delete":       {"ann", "aviary-system", access("ann", "delete", ended), ""},
		"ended, delete, none": {"cat", "aviary-system", access("cat", "delete", ended), "right `deleterecords`"},
	} {
		expect(t, p, name, req(c.user, "CREATE", "runaccesses", "", c.namespace, "a", c.object), c.says)
	}
}

func TestTheOperatorIsHeld(t *testing.T) {
	p := admitted.Server(t, admitted.Rights{})
	const refused = "only into the namespaces of runs"
	object := map[string]string{"pods": strings.NewReplacer("CONTAINER", "x", "CAPS", "").Replace(goodPod)}
	for _, resource := range []string{"pods", "secrets", "configmaps", "services", "networkpolicies"} {
		for _, op := range []string{"CREATE", "UPDATE", "DELETE"} {
			expect(t, p, op+" "+resource+" for a run", req(admitted.Operator, op, resource, "", admitted.RunNamespace, "x", object[resource]), "")
			for _, foreign := range []string{"team", "labelled", "aviary-run-" + strings.Repeat("1", 32), "aviary-system"} {
				expect(t, p, op+" "+resource+" in "+foreign, req(admitted.Operator, op, resource, "", foreign, "x", object[resource]), refused)
				// The same by anybody else is none of our business.
				expect(t, p, op+" "+resource+" in "+foreign+" by others", req("ann", op, resource, "", foreign, "x", object[resource]), "")
			}
		}
	}
	system := "aviary-system"
	expect(t, p, "lease", req(admitted.Operator, "UPDATE", "leases", "", system, "aviary-operator", ""), "")
	expect(t, p, "what the core reads", req(admitted.Operator, "CREATE", "configmaps", "", system, "run-0b1c2d3e-0000-4000-8000-000000000001", ""), "")
	expect(t, p, "readers", req(admitted.Operator, "UPDATE", "configmaps", "", system, "place", ""), "")
	expect(t, p, "the keys of the core", req(admitted.Operator, "UPDATE", "configmaps", "", system, "core-keys", ""), refused)

	managed := "metadata: {labels: {aviary.iraven.io/managed: 'true'}}"
	const others = "only the namespaces of runs"
	expect(t, p, "namespace", req(admitted.Operator, "CREATE", "namespaces", "", "", admitted.RunNamespace, managed), "")
	expect(t, p, "removal", req(admitted.Operator, "DELETE", "namespaces", "", "", admitted.RunNamespace, managed), "")
	expect(t, p, "namespace without label", req(admitted.Operator, "CREATE", "namespaces", "", "", admitted.RunNamespace, ""), others)
	expect(t, p, "other name", req(admitted.Operator, "CREATE", "namespaces", "", "", "team", managed), others)
	expect(t, p, "removal of others", req(admitted.Operator, "DELETE", "namespaces", "", "", "team", ""), others)
	expect(t, p, "removal of a labelled one", req(admitted.Operator, "DELETE", "namespaces", "", "", "labelled", managed), others)
	expect(t, p, "label on others", req(admitted.Operator, "UPDATE", "namespaces", "", "", "team", managed), "changes no namespace")
	expect(t, p, "by others", req("ann", "DELETE", "namespaces", "", "", "team", ""), "")
	// The two dry runs by which the operator knows that these rules hold (go/operator/runs/holds.go).
	expect(t, p, "its own test of the first rule", req(admitted.Operator, "CREATE", "configmaps", "", system, "aviary-self-test", ""), refused)
	expect(t, p, "its own test of the second rule", req(admitted.Operator, "CREATE", "namespaces", "", "", "aviary-self-test", managed), others)
}

const goodPod = `
spec:
  automountServiceAccountToken: false
  volumes: [{name: b, secret: {secretName: b}}, {name: c, emptyDir: {}}]
  containers: [{name: CONTAINER, image: a, securityContext: {capabilities: {drop: [ALL], add: [CAPS]}}}]
`

// TestPodsOfTheOperator is an operator that somebody took over. It may make pods in a namespace of a run, and
// none of them leads to the node or to the API server.
func TestPodsOfTheOperator(t *testing.T) {
	p := admitted.Server(t, admitted.Rights{})
	pod := func(container, caps string, changes ...string) string {
		out := strings.NewReplacer("CONTAINER", container, "CAPS", caps).Replace(goodPod)
		for i := 0; i < len(changes); i += 2 {
			if !strings.Contains(out, changes[i]) {
				t.Fatalf("nothing to change: %s", changes[i])
			}
			out = strings.Replace(out, changes[i], changes[i+1], 1)
		}
		return out
	}
	const four = "NET_ADMIN, MKNOD, SETUID, SETGID"
	first, inside := "spec:\n", "securityContext: {"
	for name, c := range map[string]struct{ pod, object, says string }{
		"keeper":             {"keeper", pod("keeper", ""), ""},
		"agent":              {"agent", pod("agent", four), ""},
		"privileged":         {"agent", pod("agent", four, inside, inside+"privileged: true, "), "not privileged"},
		"proc":               {"agent", pod("agent", four, inside, inside+"procMount: Unmasked, "), "not privileged"},
		"windows":            {"agent", pod("agent", four, inside, inside+"windowsOptions: {hostProcess: true}, "), "not privileged"},
		"port of the node":   {"agent", pod("agent", four, "image: a", "image: a, ports: [{containerPort: 1, hostPort: 1}]"), "no port of its node"},
		"network":            {"agent", pod("agent", four, first, first+"  hostNetwork: true\n"), "shares nothing"},
		"processes":          {"agent", pod("agent", four, first, first+"  hostPID: true\n"), "shares nothing"},
		"ipc":                {"agent", pod("agent", four, first, first+"  hostIPC: true\n"), "shares nothing"},
		"path of the node":   {"agent", pod("agent", four, "emptyDir: {}", "hostPath: {path: /}"), "mounts only"},
		"token by a volume":  {"agent", pod("agent", four, "emptyDir: {}", "projected: {sources: [{serviceAccountToken: {path: t}}]}"), "mounts only"},
		"file of a map":      {"agent", pod("agent", four, "emptyDir: {}", "configMap: {name: a}"), "mounts only"},
		"disk of others":     {"agent", pod("agent", four, "emptyDir: {}", "persistentVolumeClaim: {claimName: x}"), "mounts only"},
		"token":              {"agent", pod("agent", four, "automountServiceAccountToken: false", "automountServiceAccountToken: true"), "no token"},
		"token by default":   {"agent", pod("agent", four, "  automountServiceAccountToken: false\n", ""), "no token"},
		"fifth capability":   {"agent", pod("agent", four+", SYS_ADMIN"), "only the four"},
		"all capabilities":   {"agent", pod("agent", "ALL"), "only the four"},
		"keeper with one":    {"keeper", pod("keeper", "NET_ADMIN"), "only the four"},
		"agent by name":      {"keeper", pod("agent", "NET_ADMIN"), "only the four"},
		"nothing dropped":    {"agent", pod("agent", four, "drop: [ALL]", "drop: []"), "only the four"},
		"no context":         {"agent", "spec: {automountServiceAccountToken: false, containers: [{name: agent, image: a}]}", "aviary-operator"},
		"second container":   {"agent", pod("agent", four, "  containers: [", "  containers: [{name: x, image: a, securityContext: {privileged: true}}, "), "not privileged"},
		"init container":     {"agent", pod("agent", four, first, first+"  initContainers: [{name: x, image: a}]\n"), "no init container"},
		"ephemeral, at once": {"agent", pod("agent", four, first, first+"  ephemeralContainers: [{name: x, image: a}]\n"), "no ephemeral container"},
	} {
		for _, op := range []string{"CREATE", "UPDATE"} {
			expect(t, p, op+" "+name, req(admitted.Operator, op, "pods", "", admitted.RunNamespace, c.pod, c.object), c.says)
		}
		expect(t, p, "by others: "+name, req("ann", "CREATE", "pods", "", admitted.RunNamespace, c.pod, c.object), "")
	}
	expect(t, p, "ephemeral, later", req(admitted.Operator, "UPDATE", "pods", "ephemeralcontainers", admitted.RunNamespace, "agent", pod("agent", four)), "no subresource")
}

func TestTheFinalizerStays(t *testing.T) {
	p := admitted.Server(t, admitted.Rights{})
	with := func(list string) string { return "metadata: {finalizers: [" + list + "]}\n" + plain }
	const ours, other = "aviary.iraven.io/remove-run", "example.com/x"
	for name, c := range map[string]struct{ user, old, now, says string }{
		"taken off":              {"ann", with(ours), plain, "takes the finalizer off"},
		"replaced":               {"ann", with(ours), with(other), "takes the finalizer off"},
		"another one":            {"ann", with(ours + ", " + other), with(ours), ""},
		"none before":            {"ann", plain, plain, ""},
		"taken off, by operator": {admitted.Operator, with(ours), plain, ""},
	} {
		r := req(c.user, "UPDATE", "runs", "", "team", "r", c.now)
		r.Old = c.old
		expect(t, p, name, r, c.says)
	}
}

// TestWhatTheCoreSigns: the digest of the request and the name of who made it are what a client trusts a run by.
func TestWhatTheCoreSigns(t *testing.T) {
	p := admitted.Server(t, admitted.Rights{})
	with := func(digest string) string {
		return strings.Replace(plain, "createdBy: ann", "createdBy: ann, requestDigest: "+digest, 1)
	}
	one, other := "'sha384:"+strings.Repeat("a", 96)+"'", "'sha384:"+strings.Repeat("b", 96)+"'"
	for name, c := range map[string]struct{ spec, says string }{
		"none": {plain, ""}, "empty": {with("''"), ""}, "a digest": {with(one), ""},
		"half a digest": {with("'sha384:aa'"), "not a SHA-384"}, "another hash": {with("'sha256:" + strings.Repeat("a", 96) + "'"), "not a SHA-384"},
		"a line more": {with(`"sha384:` + strings.Repeat("a", 96) + `\n"`), "not a SHA-384"},
	} {
		expect(t, p, name, req("ann", "CREATE", "runs", "", "team", "r", c.spec), c.says)
	}
	by := func(name string) string { return strings.Replace(with(one), "createdBy: ann", "createdBy: "+name, 1) }
	for name, c := range map[string]struct{ old, now, says string }{
		"the same": {with(one), with(one), ""}, "still none": {plain, plain, ""},
		"another": {with(one), with(other), "Nobody changes"}, "added": {plain, with(one), "Nobody changes"},
		"taken off": {with(one), plain, "Nobody changes"}, "another name": {with(one), by("bob"), "Nobody changes"},
	} {
		for _, user := range []string{"ann", admitted.Operator, "system:serviceaccount:aviary-system:aviary-relay"} {
			r := req(user, "UPDATE", "runs", "", "team", "r", c.now)
			r.Old = c.old
			expect(t, p, user+": "+name, r, c.says)
		}
	}
}

// A person takes back a run that has not begun, once.
// Two may set spec.stop: the creator (ann) and a holder of the administrator role (carol, the verb `stopothers`;
// chart/README.md). Anybody else is refused.
func TestWhoTakesARunBack(t *testing.T) {
	p := admitted.Server(t, admitted.Rights{"carol stopothers runs team/r": true})
	run := func(stop bool, state, more string) string {
		out := plain
		if state != "" {
			out = "status: {state: " + state + "}\n" + out
		}
		if stop {
			out = strings.Replace(out, "spec: {", "spec: {stop: true, ", 1)
		}
		return strings.Replace(out, "spec: {", "spec: {"+more, 1)
	}
	if run(true, "", "") == plain {
		t.Fatal("the request of this test has no spec")
	}
	const no = "has not begun is taken back"
	for name, c := range map[string]struct{ old, now, says string }{
		"new": {run(false, "", ""), run(true, "", ""), ""}, "preparing": {run(false, "preparing", ""), run(true, "preparing", ""), ""},
		"waiting": {run(false, "waiting", ""), run(true, "waiting", ""), ""}, "starting": {run(false, "starting", ""), run(true, "starting", ""), no},
		"running": {run(false, "running", ""), run(true, "running", ""), no}, "ended": {run(false, "completed", ""), run(true, "completed", ""), no},
		"no longer": {run(true, "waiting", ""), run(false, "waiting", ""), no}, "it stays": {run(true, "interrupted", ""), run(true, "interrupted", ""), ""},
		"with a setting":    {run(false, "waiting", "settings: {a: 1}, "), run(true, "waiting", "settings: {a: 2}, "), no},
		"with a new title":  {run(false, "waiting", ""), run(true, "waiting", "title: x, "), no},
		"without its title": {run(false, "waiting", "title: x, "), run(true, "waiting", ""), no},
	} {
		r := req("ann", "UPDATE", "runs", "", "team", "r", c.now)
		r.Old = c.old
		expect(t, p, name, r, c.says)
	}
	// Another person is refused; the holder of the administrator role succeeds (todo T.20).
	other := req("bob", "UPDATE", "runs", "", "team", "r", run(true, "waiting", ""))
	other.Old = run(false, "waiting", "")
	expect(t, p, "another person", other, "takes it back")
	other.User = "carol"
	expect(t, p, "the administrator", other, "")
	expect(t, p, "made so", req("ann", "CREATE", "runs", "", "team", "r", run(true, "", "")), no)
}
