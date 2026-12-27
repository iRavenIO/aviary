// Package rendered gives tests what the chart renders. It runs `helm template`, with no cluster and no
// configuration of the person.
package rendered

import (
	"bytes"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	k8sruntime "k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/yaml"
)

var image = "registry.example.com/aviary/system@sha256:" + strings.Repeat("a", 64)

// Needed are the values without which the chart refuses.
var Needed = []string{
	"image=" + image, "keeperImage=" + image,
	"network.clusterRanges={10.42.0.0/16,10.43.0.0/16}", "network.apiServer.ranges={192.0.2.10/32}",
	"relay.clientRanges={192.0.2.10/32}", "clusterPolicy.outsideTarget=198.51.100.7:443",
	"clusterPolicy.levels[0].name=vm", "clusterPolicy.levels[0].runtimeClass=kata",
	"clusterPolicy.images[0].name=base", "clusterPolicy.images[0].reference=" + image, "clusterPolicy.images[0].for={command}",
	"clients[0].kind=Group", "clients[0].name=team", "clients[0].apiGroup=rbac.authorization.k8s.io",
}

// Dir is the chart, by a path inside this module.
func Dir() string {
	_, here, _, _ := runtime.Caller(0)
	return filepath.Join(filepath.Dir(here), "testdata/chart")
}

// Helm runs `helm template` on the chart of this repository.
func Helm(t *testing.T, namespace string, set []string, more ...string) ([]byte, string, error) {
	chart := Dir()
	// Go keeps the answer of a test until a file changes that the test itself opened inside its module. Helm
	// is another program and the chart lies outside. So the files are opened here, through a link in testdata.
	if err := filepath.WalkDir(chart+"/.", func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		_, err = os.ReadFile(path)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	args := append([]string{"template", "aviary", chart, "--namespace", namespace}, more...)
	for _, s := range set {
		args = append(args, "--set", s)
	}
	cmd := exec.Command("helm", args...)
	// No configuration of the person, so no plugin and no cluster.
	home := t.TempDir()
	cmd.Env = append(os.Environ(), "KUBECONFIG=/dev/null", "HELM_NO_PLUGINS=1",
		"HELM_CONFIG_HOME="+home, "HELM_CACHE_HOME="+home, "HELM_DATA_HOME="+home)
	var out, errs bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errs
	err := cmd.Run()
	return out.Bytes(), errs.String(), err
}

// Chart gives every object of the chart.
func Chart(t *testing.T) []*unstructured.Unstructured {
	t.Helper()
	out, errs, err := Helm(t, "aviary-system", Needed)
	if err != nil {
		t.Fatalf("helm template (the tests of the chart need helm): %v\n%s", err, errs)
	}
	return Objects(t, out)
}

// Objects reads what Helm rendered.
func Objects(t *testing.T, out []byte) []*unstructured.Unstructured {
	t.Helper()
	var list []*unstructured.Unstructured
	for doc := range strings.SplitSeq("\n"+string(out), "\n---") {
		u := &unstructured.Unstructured{}
		if err := yaml.Unmarshal([]byte(doc), &u.Object); err != nil {
			t.Fatalf("%v in\n%s", err, doc)
		}
		if len(u.Object) > 0 {
			list = append(list, u)
		}
	}
	return list
}

// All gives the objects of one kind by their names. An unknown member is an error.
func All[T any](t *testing.T, list []*unstructured.Unstructured, kind string) map[string]*T {
	t.Helper()
	out := map[string]*T{}
	for _, u := range list {
		if u.GetKind() != kind {
			continue
		}
		v := new(T)
		if err := k8sruntime.DefaultUnstructuredConverter.FromUnstructuredWithValidation(u.Object, v, true); err != nil {
			t.Fatalf("%s %s: %v", kind, u.GetName(), err)
		}
		out[u.GetName()] = v
	}
	return out
}
