package kinds

import (
	"bytes"
	"context"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"

	"k8s.io/apiextensions-apiserver/pkg/apis/apiextensions"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	crdvalidation "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/validation"
	structuralschema "k8s.io/apiextensions-apiserver/pkg/apiserver/schema"
	"k8s.io/apiextensions-apiserver/pkg/apiserver/schema/cel"
	"k8s.io/apiextensions-apiserver/pkg/apiserver/validation"
	"k8s.io/apimachinery/pkg/util/json"
	"k8s.io/apimachinery/pkg/util/validation/field"
	"sigs.k8s.io/yaml"
)

// TestGenerated makes the generated files again and compares. It needs controller-gen, which Go takes from
// its module cache or downloads once.
func TestGenerated(t *testing.T) {
	out := t.TempDir()
	cmd := exec.Command("go", "tool", "-modfile=tools/go.mod", "controller-gen", "object", "crd:maxDescLen=300",
		"paths=./v1alpha1", "output:object:dir="+out, "output:crd:dir="+out)
	cmd.Env = append(os.Environ(), "GOWORK=off")
	if text, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("controller-gen: %v\n%s", err, text)
	}
	made, err := filepath.Glob(filepath.Join(out, "*"))
	if err != nil || len(made) != 4 {
		t.Fatalf("expected 4 files, got %v (%v)", made, err)
	}
	for _, path := range made {
		here := filepath.Join("crd", filepath.Base(path))
		if strings.HasSuffix(path, ".go") {
			here = filepath.Join("v1alpha1", filepath.Base(path))
		}
		want, _ := os.ReadFile(path)
		got, err := os.ReadFile(here)
		if err != nil || !bytes.Equal(want, got) {
			t.Errorf("%s is not up to date; run `go generate .` in go/kinds", here)
		}
	}
}

type kind struct {
	schema     *structuralschema.Structural
	validator  validation.SchemaValidator
	expression *cel.Validator
}

func load(t *testing.T, plural string) kind {
	t.Helper()
	data, err := CRDs.ReadFile("crd/aviary.iraven.io_" + plural + ".yaml")
	if err != nil {
		t.Fatal(err)
	}
	var v1 apiextensionsv1.CustomResourceDefinition
	if err := yaml.UnmarshalStrict(data, &v1); err != nil {
		t.Fatal(err)
	}
	apiextensionsv1.SetDefaults_CustomResourceDefinition(&v1)
	apiextensionsv1.SetDefaults_CustomResourceDefinitionSpec(&v1.Spec)
	var crd apiextensions.CustomResourceDefinition
	if err := apiextensionsv1.Convert_v1_CustomResourceDefinition_To_apiextensions_CustomResourceDefinition(&v1, &crd, nil); err != nil {
		t.Fatal(err)
	}
	crd.Status.StoredVersions = []string{"v1alpha1"}
	// What an API server asks of a definition, with the estimate of what each expression costs.
	if errs := crdvalidation.ValidateCustomResourceDefinition(context.Background(), &crd); len(errs) > 0 {
		t.Fatalf("an API server refuses the definition of %s: %v", plural, errs.ToAggregate())
	}
	props := crd.Spec.Validation
	if props == nil {
		props = crd.Spec.Versions[0].Schema
	}
	structural, err := structuralschema.NewStructural(props.OpenAPIV3Schema)
	if err != nil {
		t.Fatal(err)
	}
	validator, _, err := validation.NewSchemaValidator(props.OpenAPIV3Schema)
	if err != nil {
		t.Fatal(err)
	}
	return kind{structural, validator, cel.NewValidator(structural, true, math.MaxUint32)}
}

func object(t *testing.T, text string) map[string]any {
	t.Helper()
	data, err := yaml.YAMLToJSON([]byte(text))
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]any{}
	if err := json.Unmarshal(data, &out); err != nil { // whole numbers stay whole, as in an API server
		t.Fatal(err)
	}
	return out
}

func (k kind) check(obj, old map[string]any) field.ErrorList {
	errs := validation.ValidateCustomResource(nil, obj, k.validator)
	var oldAny any
	if old != nil {
		oldAny = old
	}
	more, _ := k.expression.Validate(context.Background(), nil, k.schema, obj, oldAny, 10_000_000)
	return append(errs, more...)
}

const digest = "sha384:" + "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

func run(spec string) string {
	return "apiVersion: aviary.iraven.io/v1alpha1\nkind: Run\nmetadata: {name: r, namespace: team}\nspec:\n  createdBy: ann\n" + spec
}

const command = "  program: {kind: command, argv: [make, test]}\n  interaction: none\n  life: task\n"

func TestRun(t *testing.T) {
	k := load(t, "runs")
	good := map[string]string{
		"command": command,
		"agent": `  program: {kind: agent, agent: coder}
  interaction: none
  life: task
  level: container
  labels: {team: core}
  settings: {run.network.mode: allowlist, run.agent.model: x}
  inputs:
    prompt: {kubernetesSecret: {name: work, key: prompt}}
    files: {kind: git, url: "https://git.example.com/a/b.git", ref: main}
  secrets:
  - {name: api, use: {slot: api-key, choice: key}}
  - {name: git, use: {hosts: [git.example.com], header: authorization, format: "Basic {secret}"}, source: {kubernetesSecret: {name: git, key: token}}}
`,
		"a clone of a commit": command + "  inputs: {files: {kind: git, url: \"https://git.example.com/a\", commit: \"" + strings.Repeat("a", 64) + "\", depth: 1000, exclude: [\"*.pem\"]}}\n",
		"private clone":       command + "  inputs: {files: {kind: git, url: \"https://git.example.com:8443/a\", kubernetesSecret: {name: git, key: token}}}\n",
		"session":             "  program: {kind: command, argv: [sh], cwd: /work}\n  interaction: terminal\n  life: session\n  idleMinutes: 5\n",
		"archive":             command + "  inputs: {files: {kind: archive, bytes: 5, digest: \"" + digest + "\"}}\n",
	}
	for name, spec := range good {
		if errs := k.check(object(t, run(spec)), nil); len(errs) > 0 {
			t.Errorf("%s: %v", name, errs.ToAggregate())
		}
	}
	bad := map[string][2]string{
		"no creator":              {strings.Replace(run(command), "  createdBy: ann\n", "", 1), "createdBy"},
		"agent, no prompt":        {run("  program: {kind: agent, agent: coder}\n  interaction: none\n  life: task\n"), "needs a prompt"},
		"agent, session":          {run("  program: {kind: agent, agent: coder}\n  interaction: none\n  life: session\n  inputs: {prompt: {kubernetesSecret: {name: a, key: b}}}\n"), "needs a prompt"},
		"command with prompt":     {run(command + "  inputs: {prompt: {kubernetesSecret: {name: a, key: b}}}\n"), "takes no prompt"},
		"paused session":          {run("  program: {kind: command, argv: [sh]}\n  interaction: terminal\n  life: session\n  pausedStatus: 75\n"), "only a task"},
		"paused with 0":           {run(command + "  pausedStatus: 0\n"), "pausedStatus"},
		"idle task":               {run(command + "  idleMinutes: 5\n"), "only a session"},
		"both programs":           {run("  program: {kind: command, argv: [a], agent: coder}\n  interaction: none\n  life: task\n"), "a command has argv"},
		"path with ..":            {run("  program: {kind: command, argv: [a], cwd: /work/../etc}\n  interaction: none\n  life: task\n"), "no part of a path"},
		"host pattern":            {run(command + "  secrets: [{name: a, use: {hosts: [\"*.example.com\"], header: x}}]\n"), "hosts"},
		"slot and hosts":          {run(command + "  secrets: [{name: a, use: {slot: a, choice: b, hosts: [a.example.com], header: x}}]\n"), "either slot"},
		"secret twice":            {run(command + "  secrets: [{name: Big, use: {slot: a, choice: b}}]\n"), "name"},
		"password in url":         {run(command + "  inputs: {files: {kind: git, url: \"https://u:p@git.example.com/a\"}}\n"), "url"},
		"a short commit":          {run(command + "  inputs: {files: {kind: git, url: \"https://git.example.com/a\", commit: abc123}}\n"), "commit"},
		"a history too deep":      {run(command + "  inputs: {files: {kind: git, url: \"https://git.example.com/a\", depth: 1001}}\n"), "depth"},
		"too many patterns":       {run(command + "  inputs: {files: {kind: git, url: \"https://git.example.com/a\", exclude: [" + strings.Repeat("a,", 100) + "a" + "]}}\n"), "exclude"},
		"a pattern too long":      {run(command + "  inputs: {files: {kind: git, url: \"https://git.example.com/a\", exclude: [" + strings.Repeat("a", 201) + "]}}\n"), "exclude"},
		"an archive with a depth": {run(command + "  inputs: {files: {kind: archive, bytes: 5, digest: \"" + digest + "\", depth: 1}}\n"), "belong to a clone"},
		"archive and secret":      {run(command + "  inputs: {files: {kind: archive, bytes: 5, digest: \"" + digest + "\", kubernetesSecret: {name: a, key: b}}}\n"), "an archive has"},
		"digest and secret":       {run("  program: {kind: agent, agent: coder}\n  interaction: terminal\n  life: session\n  inputs: {prompt: {bytes: 4, digest: \"" + digest + "\", kubernetesSecret: {name: a, key: b}}}\n"), "either bytes"},
		"unknown level":           {run(command + "  level: none\n"), "level"},
		"label":                   {run(command + "  labels: {A: x}\n"), "a label"},
	}
	for name, c := range bad {
		errs := k.check(object(t, c[0]), nil)
		if len(errs) == 0 || !strings.Contains(errs.ToAggregate().Error(), c[1]) {
			t.Errorf("%s: wanted a refusal with %q, got %v", name, c[1], errs.ToAggregate())
		}
	}
}

func TestRequestNeverChanges(t *testing.T) {
	k := load(t, "runs")
	settings := func(v string) map[string]any {
		return object(t, run(command+"  settings: {run.network.mode: "+v+"}\n"))
	}
	if errs := k.check(settings("open"), settings("allowlist")); !strings.Contains(errs.ToAggregate().Error(), "cannot be changed") {
		t.Errorf("a setting changed: %v", errs)
	}
	old := object(t, run(command))
	for name, text := range map[string]string{
		"creator": strings.Replace(run(command), "ann", "bob", 1),
		"argv":    strings.Replace(run(command), "make, test", "make, push", 1),
		"added":   run(command + "  title: x\n"),
	} {
		if errs := k.check(object(t, text), old); !strings.Contains(errs.ToAggregate().Error(), "cannot be changed") {
			t.Errorf("%s: %v", name, errs)
		}
	}
	same := object(t, run(command))
	same["status"] = map[string]any{"state": "waiting"}
	if errs := k.check(same, old); len(errs) > 0 {
		t.Errorf("a status is no change of the request: %v", errs)
	}
}

func TestRunAccess(t *testing.T) {
	k := load(t, "runaccesses")
	key := "MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAE" + strings.Repeat("A", 128)
	form := "metadata: {name: a}\nspec: {createdBy: ann, role: ROLE, validMinutes: MIN, publicKey: KEY, TARGET}\n"
	beside := "run: {name: r, uid: 0b1c2d3e-0000-4000-8000-000000000001}"
	make := func(role, minutes, key, target string) map[string]any {
		return object(t, strings.NewReplacer("ROLE", role, "MIN", minutes, "KEY", key, "TARGET", target).Replace(form))
	}
	first := make("use", "60", key, beside)
	if errs := k.check(first, nil); len(errs) > 0 {
		t.Fatal(errs.ToAggregate())
	}
	if errs := k.check(make("delete", "5", key, "endedRun: run_01HZZZZZZZZZZZZZZZZZZZZZZZ"), nil); len(errs) > 0 {
		t.Fatal(errs.ToAggregate())
	}
	for name, obj := range map[string]map[string]any{
		"finer role": make("view", "60", key, beside),
		"two days":   make("use", "2880", key, beside),
		"never":      make("use", "0", key, beside),
		"other key":  make("use", "60", "MCowBQYDK2VwAyEA"+strings.Repeat("A", 43)+"=", beside),
		"both":       make("use", "60", key, beside+", endedRun: run_01HZZZZZZZZZZZZZZZZZZZZZZZ"),
		"neither":    make("use", "60", key, "createdBy: ann"),
		"no name":    make("use", "60", key, "run: {name: \"r/../x\", uid: 0b1c2d3e-0000-4000-8000-000000000001}"),
		"big name":   make("use", "60", key, "run: {name: Run, uid: 0b1c2d3e-0000-4000-8000-000000000001}"),
		"no uid":     make("use", "60", key, "run: {name: r}"),
	} {
		if errs := k.check(obj, nil); len(errs) == 0 {
			t.Errorf("%s: accepted", name)
		}
	}
	if errs := k.check(make("delete", "60", key, beside), first); len(errs) == 0 {
		t.Error("the role of an access changed")
	}
}

func TestClusterPolicy(t *testing.T) {
	k := load(t, "clusterpolicies")
	form := `metadata: {name: aviary}
spec:
  levels: [{name: vm, runtimeClass: kata}]
  images: [{name: base, reference: "registry.example.com/aviary/base@sha256:` + strings.Repeat("a", 64) + `", for: [command]}]
  guardExceptions: [{host: git.example.com, port: 443, reason: "The code is there."}]
  outsideTarget: "192.0.2.80:443"
`
	if errs := k.check(object(t, form), nil); len(errs) > 0 {
		t.Fatal(errs.ToAggregate())
	}
	for _, host := range []string{
		"kubernetes.default", "kubernetes.default.svc", "kubernetes.default.svc.cluster.local", "core.aviary-system", "core.aviary-system.svc.cluster.local",
		"KUBERNETES.default.svc", "kubernetes.default.svc.", "kubernetes", "10.43.0.1", "10.1", "a.0x7f",
	} {
		if errs := k.check(object(t, strings.Replace(form, "host: git.example.com", "host: \""+host+"\"", 1)), nil); len(errs) == 0 {
			t.Errorf("the exception %s: accepted", host)
		}
	}
	for name, text := range map[string]string{
		"no outside":     strings.Replace(form, "  outsideTarget: \"192.0.2.80:443\"\n", "", 1),
		"outside, name":  strings.Replace(form, "192.0.2.80:443", "example.com:443", 1),
		"outside, bare":  strings.Replace(form, "192.0.2.80:443", "192.0.2.80", 1),
		"second policy":  strings.Replace(form, "name: aviary", "name: other", 1),
		"vm, no runtime": strings.Replace(form, ", runtimeClass: kata", "", 1),
		"a tag":          strings.Replace(form, "@sha256:"+strings.Repeat("a", 64), ":latest", 1),
		"an address":     strings.Replace(form, "host: git.example.com", "host: \"*\"", 1),
		"no levels":      strings.Replace(form, "levels: [{name: vm, runtimeClass: kata}]", "levels: []", 1),
		"another word":   form + "  secrets: yes-please\n",
		"a large letter": form + "  secrets: Allow\n",
		"an empty word":  form + "  secrets: \"\"\n",
	} {
		if errs := k.check(object(t, text), nil); len(errs) == 0 {
			t.Errorf("%s: accepted", name)
		}
	}
}

// TestOnlyTheWordAllowsSecrets: a policy of before the member, and every other value, refuses.
func TestOnlyTheWordAllowsSecrets(t *testing.T) {
	k := load(t, "clusterpolicies")
	for word, want := range map[v1alpha1.SecretsMode]bool{"": false, v1alpha1.SecretsRefuse: false, "yes": false, v1alpha1.SecretsSealed: false, v1alpha1.SecretsAllow: true} {
		spec := v1alpha1.ClusterPolicySpec{Secrets: word}
		if got := spec.AllowsSecrets(); got != want {
			t.Errorf("%q: %v", word, got)
		}
		if got := spec.AllowsSealed(); got != (want || word == v1alpha1.SecretsSealed) {
			t.Errorf("sealed, %q: %v", word, got)
		}
	}
	form := `metadata: {name: aviary}
spec:
  levels: [{name: container}]
  images: [{name: base, reference: "registry.example.com/aviary/base@sha256:` + strings.Repeat("a", 64) + `", for: [command]}]
  outsideTarget: "192.0.2.80:443"
`
	for _, text := range []string{form, form + "  secrets: refuse\n", form + "  secrets: sealed\n", form + "  secrets: allow\n"} {
		if errs := k.check(object(t, text), nil); len(errs) > 0 {
			t.Error(errs.ToAggregate())
		}
	}
}

// TestSameWordsAsTheRunAPI holds the lists and forms that both the kinds and the run API have against
// each other.
func TestSameWordsAsTheRunAPI(t *testing.T) {
	data, err := os.ReadFile("testdata/openapi.yaml") // a link: Go runs a test again only for files inside its module
	if err != nil {
		t.Fatal(err)
	}
	var api struct {
		Components struct {
			Schemas map[string]struct {
				Enum    []string
				Pattern string
			}
		}
	}
	if err := yaml.Unmarshal(data, &api); err != nil {
		t.Fatal(err)
	}
	k := load(t, "runs")
	status := k.schema.Properties["status"].Properties
	spec := k.schema.Properties["spec"].Properties
	enum := func(s structuralschema.Structural) string {
		var out []string
		for _, v := range s.ValueValidation.Enum {
			out = append(out, v.Object.(string))
		}
		return strings.Join(out, " ")
	}
	for name, got := range map[string]string{
		"RunState":  enum(status["state"]),
		"Level":     enum(spec["level"]),
		"EndReason": enum(status["end"].Properties["reason"]),
	} {
		if want := strings.Join(api.Components.Schemas[name].Enum, " "); want == "" || got != want {
			t.Errorf("%s: the kind has %q, the run API %q", name, got, want)
		}
	}
	for name, got := range map[string]string{
		"RunId":      status["id"].ValueValidation.Pattern,
		"Digest":     status["resultDigest"].ValueValidation.Pattern,
		"SecretName": spec["secrets"].Items.Properties["name"].ValueValidation.Pattern,
	} {
		if want := api.Components.Schemas[name].Pattern; want == "" || got != want {
			t.Errorf("%s: the kind has %q, the run API %q", name, got, want)
		}
	}
}

// TestARunIsTakenBack: `stop` is the one thing of a request that changes, and only to true.
func TestARunIsTakenBack(t *testing.T) {
	session := strings.Replace(command, "life: task", "life: session", 1)
	k, full := load(t, "runs"), session+"  title: x\n  idleMinutes: 5\n"
	for name, c := range map[string]struct {
		old, now string
		good     bool
	}{
		"taken back": {full, full + "  stop: true\n", true}, "from false": {full + "  stop: false\n", full + "  stop: true\n", true},
		"it stays": {full + "  stop: true\n", full + "  stop: true\n", true}, "no longer": {full + "  stop: true\n", full, false},
		"back to false": {full + "  stop: true\n", full + "  stop: false\n", false},
		"with a title":  {full, strings.Replace(full, "title: x", "title: y", 1) + "  stop: true\n", false},
		"without one":   {full, strings.Replace(full, "  title: x\n", "", 1) + "  stop: true\n", false},
		"with a time":   {session, session + "  idleMinutes: 5\n  stop: true\n", false},
		"later":         {full + "  stop: true\n", strings.Replace(full, "title: x", "title: y", 1) + "  stop: true\n", false},
	} {
		if errs := k.check(object(t, run(c.now)), object(t, run(c.old))); (len(errs) == 0) != c.good {
			t.Errorf("%s: %v", name, errs)
		}
	}
	// The API server allows a rule only so much time, too little to compare the lists. The admission part compares those, and
	// a run that was taken back never starts, whatever they are.
	lists := []string{"stop", "labels", "program", "inputs", "secrets", "settings", "policy", "results"}
	rule := k.schema.Properties["spec"].XValidations[0].Rule
	for name := range k.schema.Properties["spec"].Properties {
		if !slices.Contains(lists, name) && !strings.Contains(rule, "self."+name+" == oldSelf."+name) {
			t.Errorf("%s may change when a run is taken back", name)
		}
	}
}
