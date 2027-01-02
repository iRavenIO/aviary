package main

import (
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/client/internal/stand"
)

const given = "stand-in-value-0123456789"

// shelf is an API server with Secrets, over plain HTTP on this machine as kubectl proxy is.
type shelf struct {
	mu      sync.Mutex
	secrets map[string]map[string]any
	calls   []string
	fail    int
}

func (s *shelf) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	defer s.mu.Unlock()
	body, _ := io.ReadAll(r.Body)
	s.calls = append(s.calls, r.Method+" "+r.URL.Path)
	answer := func(status int, value any) {
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(value)
	}
	if s.fail != 0 {
		answer(s.fail, map[string]string{"message": "refused: " + string(body) + given})
		return
	}
	var sent map[string]any
	_ = json.Unmarshal(body, &sent)
	name := strings.TrimPrefix(r.URL.Path, "/api/v1/namespaces/team/secrets/")
	switch {
	case r.Method == http.MethodPost:
		meta := sent["metadata"].(map[string]any)
		name = meta["name"].(string)
		if s.secrets[name] != nil {
			answer(409, map[string]string{"reason": "AlreadyExists", "message": string(body)})
			return
		}
		meta["uid"], meta["resourceVersion"] = "u", "1"
		s.secrets[name] = sent
	case s.secrets[name] == nil:
		answer(404, map[string]string{})
		return
	case r.Method == http.MethodPatch:
		s.secrets[name]["data"] = sent["data"]
	case r.Method == http.MethodDelete:
		defer delete(s.secrets, name)
	}
	answer(200, s.secrets[name])
}

func (s *shelf) value(name string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	data, _ := s.secrets[name]["data"].(map[string]any)
	text, _ := data["value"].(string)
	value, _ := base64.StdEncoding.DecodeString(text)
	return string(value)
}

// ofCluster gives an API server and the file of a place that reaches it.
func ofCluster(t *testing.T) (*shelf, string) {
	t.Helper()
	s := &shelf{secrets: map[string]map[string]any{}}
	server := httptest.NewServer(s)
	t.Cleanup(server.Close)
	core := stand.New(t, fixtures)
	path := core.File(core.Core)
	text, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var place map[string]any
	if err := json.Unmarshal(text, &place); err != nil {
		t.Fatal(err)
	}
	delete(place, "server")
	delete(place, "token_file")
	delete(place, "ca_file")
	key := filepath.Join(t.TempDir(), "key")
	if _, err := client.NewKeyFile(key); err != nil {
		t.Fatal(err)
	}
	place["api"], place["namespace"], place["relay"], place["key_file"] = server.URL, "team", server.URL+"/relay", key
	text, _ = json.Marshal(place)
	// The paths of the file are seen from its folder.
	to := filepath.Join(filepath.Dir(path), "cluster.json")
	if err := os.WriteFile(to, text, 0o600); err != nil {
		t.Fatal(err)
	}
	return s, to
}

// feed makes a pipe with the text the standard input of `secret set`.
func feed(t *testing.T, text string) {
	t.Helper()
	read, write, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	was := input
	input = read
	t.Cleanup(func() { input = was; _ = read.Close() })
	go func() {
		_, _ = io.WriteString(write, text)
		_ = write.Close()
	}()
}

// unsaid fails when the output holds the value, in clear or as it travels.
func unsaid(t *testing.T, output string) {
	t.Helper()
	for _, never := range []string{given, base64.StdEncoding.EncodeToString([]byte(given))} {
		if strings.Contains(output, never) {
			t.Errorf("the value was shown: %s", output)
		}
	}
	tame(t, output)
}

func TestSecretSetReplaceAndRemove(t *testing.T) {
	s, place := ofCluster(t)
	feed(t, given+"\r\n")
	code, out, trouble := call(t, "secret", "set", "anthropic", "--place", place, "--host", "api.anthropic.com")
	unsaid(t, out+trouble)
	if code != 0 || trouble != "" || s.value("anthropic") != given || !strings.Contains(out, "stored in team, for api.anthropic.com.") ||
		!strings.Contains(out, "aviary-run secret rights anthropic --place "+place+" | kubectl apply -f -") {
		t.Fatal(code, out, trouble)
	}
	// What is there is not written over without the word.
	feed(t, "another-value")
	code, out, trouble = call(t, "secret", "set", "anthropic", "--place", place, "--host", "api.anthropic.com")
	unsaid(t, out+trouble)
	if code != exitUnavailable || s.value("anthropic") != given || !strings.Contains(trouble, "--replace") {
		t.Error(code, trouble)
	}
	feed(t, "another-value\n")
	code, out, trouble = call(t, "secret", "set", "--replace", "--json", "anthropic", "--place", place)
	unsaid(t, out+trouble)
	if code != 0 || s.value("anthropic") != "another-value" || !strings.Contains(out, `"replaced":true`) || strings.Contains(out, "another-value") {
		t.Error(code, out, trouble)
	}
	if code, out, trouble = call(t, "secret", "remove", "anthropic", "--place", place); code != 0 || len(s.secrets) != 0 {
		t.Error(code, out, trouble)
	}
}

func TestASecretThatAviaryDidNotMake(t *testing.T) {
	s, place := ofCluster(t)
	s.secrets["theirs"] = map[string]any{"metadata": map[string]any{"uid": "u", "resourceVersion": "1",
		"labels": map[string]any{"aviary.iraven.io/allow": "use"}}, "data": map[string]any{"value": "b2xk"}}
	for _, args := range [][]string{{"set", "theirs", "--host", "a.example.com"}, {"set", "theirs", "--replace"}, {"remove", "theirs"}} {
		feed(t, given)
		code, out, trouble := call(t, append([]string{"secret", "--place", place}, args...)...)
		unsaid(t, out+trouble)
		if code != exitUnavailable || s.value("theirs") != "old" {
			t.Error(args, code, trouble)
		}
	}
}

// Whatever stands on the command line by mistake is not repeated, and nothing is sent.
func TestAValueAsAnArgument(t *testing.T) {
	s, place := ofCluster(t)
	for _, args := range [][]string{
		{"set", "s", given, "--host", "a.example.com"}, {"set", "s", "--host", "a.example.com", given}, {"set", "s", "--value", given},
		{"set", "s", "--value=" + given}, {"set", "s", "-" + given}, {"set", "s", "--replace=" + given}, {"set", "s", "--json=" + given},
		{"set", "s", "--", given, "--" + given}, {given}, {given, "s"}, {"set", "Sk-" + given, "--host", "a.example.com"},
		{"remove", "s", given}, {"rights", "s", given}, {"remove", "s", "--host", given}, {"set", "s"},
	} {
		feed(t, "")
		code, out, trouble := call(t, append([]string{"secret", "--place", place}, args...)...)
		unsaid(t, out+trouble)
		if code != exitUsage {
			t.Error(args, code, trouble)
		}
	}
	// A value of the environment is not taken either.
	t.Setenv("AVIARY_SECRET", given)
	feed(t, "")
	if code, _, _ := call(t, "secret", "set", "s", "--place", place, "--host", "a.example.com"); code == 0 {
		t.Error("an empty input was stored")
	}
	if len(s.calls) != 0 {
		t.Error("something was sent:", s.calls)
	}
}

func TestAServerThatRepeatsTheValue(t *testing.T) {
	s, place := ofCluster(t)
	for _, status := range []int{400, 403, 422, 500} {
		s.fail = status
		for _, more := range [][]string{{}, {"--json"}, {"--replace"}} {
			feed(t, given)
			code, out, trouble := call(t, append([]string{"secret", "set", "s", "--place", place, "--host", "a.example.com"}, more...)...)
			unsaid(t, out+trouble)
			if code != exitUnavailable || strings.Contains(out+trouble, "refused:") {
				t.Error(status, code, out, trouble)
			}
		}
	}
	// A value that is too long or has a space is refused here, and not repeated.
	s.fail, s.calls = 0, nil
	for _, bad := range []string{given + " x", given + "\n" + given, strings.Repeat("a", mostValue+1), "short"} {
		feed(t, bad)
		code, out, trouble := call(t, "secret", "set", "s", "--place", place, "--host", "a.example.com")
		unsaid(t, out+trouble)
		if code == 0 || len(s.calls) != 0 || strings.Contains(out+trouble, "aaaaaaaa") {
			t.Error(code, trouble, s.calls)
		}
	}
}

func TestSecretRights(t *testing.T) {
	s, place := ofCluster(t)
	code, out, trouble := call(t, "secret", "rights", "anthropic", "--place", place)
	want := `apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: "aviary-key-anthropic", namespace: "team"}
rules:
  - {apiGroups: [""], resources: ["secrets"], resourceNames: ["anthropic"], verbs: ["get"]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: "aviary-key-anthropic", namespace: "team"}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: "aviary-key-anthropic"}
subjects:
  - {kind: ServiceAccount, name: "aviary-operator", namespace: "aviary-system"}
`
	if code != 0 || out != want || trouble != "" {
		t.Error(code, out, trouble)
	}
	code, out, _ = call(t, "secret", "rights", "anthropic", "--place", place, "--json")
	var list struct{ Items []struct{ Kind string } }
	if err := json.Unmarshal([]byte(out), &list); err != nil || code != 0 || len(list.Items) != 2 || strings.Count(out, `"verbs":["get"]`) != 1 {
		t.Error(code, out, err)
	}
	// It changes nothing: nobody was asked.
	if len(s.calls) != 0 {
		t.Error(s.calls)
	}
	p := stand.New(t, fixtures)
	if code, _, _ := call(t, "secret", "rights", "anthropic", "--place", p.File(p.Core)); code != exitUsage {
		t.Error("a place without a namespace:", code)
	}
}

// atATerminal makes the input a terminal whose modes this test sees.
func atATerminal(t *testing.T, while func()) (restored *bool) {
	t.Helper()
	restored = new(bool)
	was := hide
	hide = func(*os.File) (func(), bool, error) {
		if while != nil {
			while()
		}
		return func() { *restored = true }, true, nil
	}
	t.Cleanup(func() { hide = was })
	return restored
}

// silent is an input on which nothing comes.
func silent(t *testing.T) {
	t.Helper()
	read, write, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	was := input
	input = read
	// The end of the input lets the reader go that was left behind.
	t.Cleanup(func() { input = was; _ = write.Close() })
}

func TestTheEchoIsBackAfterAnInterrupt(t *testing.T) {
	for _, sig := range []syscall.Signal{syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGQUIT, syscall.SIGTSTP} {
		s, place := ofCluster(t)
		silent(t)
		restored := atATerminal(t, func() { _ = syscall.Kill(os.Getpid(), sig) })
		code, out, trouble := call(t, "secret", "set", "s", "--place", place, "--host", "a.example.com")
		if code != exitFailed || !*restored || len(s.calls) != 0 || !strings.Contains(trouble, "interrupted") {
			t.Error(sig, code, *restored, out, trouble)
		}
	}
}

func TestAtATerminal(t *testing.T) {
	s, place := ofCluster(t)
	restored := atATerminal(t, nil)
	feed(t, "xx\x15"+given+"z\x7f\nrm -rf /\n")
	code, out, trouble := call(t, "secret", "set", "s", "--place", place, "--host", "a.example.com")
	unsaid(t, out+trouble)
	if code != 0 || !*restored || s.value("s") != given || !strings.HasPrefix(trouble, "Value (not shown): \n") {
		t.Error(code, *restored, s.value("s") == given, out, trouble)
	}
	// An input that ends before Enter stores no part of a value.
	for _, cut := range []string{given, given + "\x04", strings.Repeat("a", mostValue+2) + "\n"} {
		*restored = false
		feed(t, cut)
		code, out, trouble := call(t, "secret", "set", "t", "--place", place, "--host", "a.example.com")
		unsaid(t, out+trouble)
		if code != exitFailed || !*restored || s.secrets["t"] != nil {
			t.Error(code, *restored, trouble)
		}
	}
}

// The value is sealed to the host of the gateway's address, so the request names it, and only for the agent's sign-in.
func TestTheKeyOfAModelGatewayNamesItsHost(t *testing.T) {
	t.Setenv("HOLD", given)
	secrets := list{"name=model,slot=maker,choice=gateway-key,env=HOLD", "name=b,host=b.example.com,header=x-key,variable=B_KEY,env=HOLD"}
	with := func(address string) (string, error) {
		o := options{agent: "maker", terminal: true, secrets: secrets}
		if address != "" {
			o.settings = list{"run.agent.modelGateway.address=" + address}
		}
		j, err := o.job(nil)
		if err != nil {
			return "", err
		}
		text, err := json.Marshal(j.request.Secrets)
		return string(text), err
	}
	text, err := with(`"https://Models.example.com/huginn"`)
	if err != nil || !strings.Contains(text, `"slot":"maker","choice":"gateway-key","hosts":["models.example.com"]`) || !strings.Contains(text, `"hosts":["b.example.com"]`) {
		t.Error(text, err)
	}
	if text, err = with(""); err != nil || strings.Contains(text, "models.example.com") {
		t.Error(text, err)
	}
	if _, err = with(`"no address"`); err == nil {
		t.Error("an address without a host is taken")
	}
}

func TestASecretOfTheClusterInARun(t *testing.T) {
	t.Setenv("HOLD", given)
	j, err := (&options{secrets: list{"name=model,from=anthropic,host=api.anthropic.com,header=x-api-key,variable=ANTHROPIC_API_KEY"}}).job([]string{"true"})
	if err != nil {
		t.Fatal(err)
	}
	text, _ := json.Marshal(j.request.Secrets)
	if len(j.values) != 0 || !strings.Contains(string(text), `"source":{"kubernetes_secret":{"name":"anthropic","key":"value"}}`) {
		t.Errorf("%s %d", text, len(j.values))
	}
	const header = ",host=a.example.com,header=x-key,variable=A_KEY"
	const bare = "name=a,from=s,host=a.example.com,header=x-key"
	if _, err := (&options{secrets: list{bare + ",variable=A_KEY,format=Bearer {secret}"}}).job([]string{"true"}); err != nil {
		t.Error(err)
	}
	// No keeper takes these.
	for _, bad := range []string{
		bare, bare + ",variable=A_KEY,host=b.example.com", bare + ",variable=A_KEY,format={secret};v=1",
		bare + ",variable=A_KEY,format=Bearer",
	} {
		if _, err := (&options{secrets: list{bad}}).job([]string{"true"}); err == nil {
			t.Error("taken: " + bad)
		}
	}
	for _, bad := range [][]string{
		{"name=a,from=s,env=HOLD" + header}, {"name=a,from=s,file=/dev/null" + header}, {"name=a" + header},
		{"name=a,from=s,slot=x,choice=y"}, {"name=a,from=Sk-" + given + header},
		{"name=a,from=s" + header, "name=a,env=HOLD" + header}, {"name=a,env=HOLD" + header, "name=a,from=s" + header},
	} {
		if _, err := (&options{secrets: bad}).job([]string{"true"}); err == nil || strings.Contains(err.Error(), given) {
			t.Error(bad, err)
		}
	}
}

func TestAWarningForAKeyInAVariable(t *testing.T) {
	p := stand.New(t, fixtures)
	p.Preparing = 0
	t.Setenv("MY_Password", "hunter2-hunter2")
	code, out, trouble := call(t, "create", "--place", p.File(p.Core), "--env", "OPENAI_api_KEY=plain-word-1", "--env", "MY_Password",
		"--env", "A=sk-ant-0001", "--env", "B=ghp_0002", "--env", "C=github_pat_0003", "--env", "D=AKIA0004", "--env", "E=xoxb-0005",
		"--env", "F_TOKEN=", "--env", "G_SECRET=x", "--env", "CI=true", "--env", "H=ask-me", "--", "true")
	if code != 0 {
		t.Fatal(code, trouble)
	}
	for _, name := range []string{"OPENAI_api_KEY", "MY_Password", "A", "B", "C", "D", "E", "F_TOKEN", "G_SECRET"} {
		if !strings.Contains(trouble, "aviary-run: --env "+name+" looks like a key") {
			t.Error("no warning for", name, trouble)
		}
	}
	if strings.Contains(trouble, "--env CI ") || strings.Contains(trouble, "--env H ") || !strings.Contains(trouble, "secret set") {
		t.Error(trouble)
	}
	for _, value := range []string{"plain-word-1", "hunter2", "sk-ant", "ghp_", "github_pat_", "AKIA", "xoxb"} {
		if strings.Contains(out+trouble, value) {
			t.Error("a value was shown:", value, trouble)
		}
	}
	// The run got what was said.
	if !strings.Contains(string(p.Input("environment")), "sk-ant-0001") {
		t.Errorf("%s", p.Input("environment"))
	}
	for _, args := range []string{"sk-ant-0001", "sk-ant-0001=x"} {
		_, out, trouble := call(t, "create", "--place", p.File(p.Core), "--env", args, "--", "true")
		if strings.Contains(out+trouble, "sk-ant") {
			t.Error("a key in the place of a name was shown:", trouble)
		}
	}
}
