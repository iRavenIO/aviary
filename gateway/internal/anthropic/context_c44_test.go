package anthropic

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"gitlab.com/koushamad/aviary/gateway/internal/wire"
)

// Security: only one header value that is exactly one of the five classes
// gives a class. Case, spaces, two values, a long value and an unknown value
// give none, so the event has no key and the reader counts it as main.
func TestRequestClassOf(t *testing.T) {
	for _, c := range wire.RequestClasses {
		if got := RequestClassOf([]string{c}); got != c {
			t.Errorf("%q gave %q", c, got)
		}
	}
	bad := map[string][]string{
		"missing":       nil,
		"empty":         {""},
		"unknown":       {"sidechain"},
		"upper case":    {"Main"},
		"all caps":      {"SUBAGENT"},
		"leading space": {" main"},
		"trailing tab":  {"main\t"},
		"inner space":   {"sub agent"},
		"list in one":   {"main, subagent"},
		"two values":    {"main", "main"},
		"two classes":   {"main", "subagent"},
		"10 kB value":   {"main" + strings.Repeat("a", 10<<10)},
		"control":       {"main\x00"},
		"non-ASCII":     {"maín"},
	}
	for name, values := range bad {
		if got := RequestClassOf(values); got != "" {
			t.Errorf("%s: gave %q", name, got)
		}
	}
}

func classOf(t *testing.T, info Info) (string, bool) {
	t.Helper()
	h := newHarness(t)
	body := `{"model":"m","messages":[{"role":"user","content":"hi"}]}`
	e := contextEvent(t, h.exchange(info, []byte(body), 200, "application/json", emptyAnswer, 0))
	if err := e.Validate(); err != nil {
		t.Fatal(err)
	}
	c, ok := e.Attrs.Strings[wire.AttrRequestClass]
	return c, ok
}

// The class reaches the context event under requestClass; a request without
// it gives no key. Begin checks the value again, so a caller that did not use
// RequestClassOf cannot put another value on the event.
func TestRequestClassOnTheContextEvent(t *testing.T) {
	if c, ok := classOf(t, Info{RequestClass: "subagent"}); !ok || c != "subagent" {
		t.Errorf("class %q %v", c, ok)
	}
	if c, ok := classOf(t, Info{}); ok {
		t.Errorf("no header gave %q", c)
	}
	for _, bad := range []string{"Main", "other", " main", strings.Repeat("m", 10<<10)} {
		if c, ok := classOf(t, Info{RequestClass: bad}); ok {
			t.Errorf("%.20q gave %q", bad, c)
		}
	}
}

func mcpBody(tools []string) []byte {
	return []byte(`{"model":"m","tools":[` + strings.Join(tools, ",") + `],"messages":[{"role":"user","content":"hi"}]}`)
}

func mcpEvent(t *testing.T, tools []string) wire.Event {
	t.Helper()
	h := newHarness(t)
	e := contextEvent(t, h.exchange(Info{}, mcpBody(tools), 200, "application/json", emptyAnswer, 0))
	if err := e.Validate(); err != nil {
		t.Fatalf("the event does not validate: %v", err)
	}
	if _, err := wire.Encode(e); err != nil {
		t.Fatalf("the event does not encode: %v", err)
	}
	return e
}

func groupSum(list []wire.MCPServer) int64 {
	var n int64
	for _, g := range list {
		n += g.Bytes
	}
	return n
}

// Security: the groups carry server names, counts and bytes only. A name
// with a control character, with non-ASCII, empty (mcp__, mcp____x) counts
// under other; a name of 64 bytes is kept and a longer one counts under other; a name without a second "__" counts
// under other. No description, schema or tool name reaches the event.
func TestMCPServerGroups(t *testing.T) {
	long := strings.Repeat("s", 200)
	def := func(name string) string {
		return `{"name":` + jsonStr(name) + `,"description":"DESCSECRET","input_schema":{"type":"object","properties":{"SCHEMASECRET":{}}}}`
	}
	tools := map[string]string{
		"a1":    def("mcp__alpha__TOOLSECRET1"),
		"a2":    def("mcp__alpha__TOOLSECRET2"),
		"b":     def("mcp__beta-2__run"),
		"solo":  def("mcp__solo"),
		"bash":  def("Bash"),
		"empty": def("mcp__"),
		"four":  def("mcp____x"),
		"ctrl":  def("mcp__al\x01pha__x"),
		"utf":   def("mcp__alphä__x"),
		"long":  def("mcp__" + long + "__x"),
		"edge":  def("mcp__" + long[:64] + "__x"),
	}
	list := make([]string, 0, len(tools))
	for _, k := range []string{"a1", "a2", "b", "solo", "bash", "empty", "four", "ctrl", "utf", "long", "edge"} {
		list = append(list, tools[k])
	}
	e := mcpEvent(t, list)
	n := func(keys ...string) int64 {
		var s int64
		for _, k := range keys {
			s += int64(len(tools[k]))
		}
		return s
	}
	want := map[string]wire.MCPServer{
		"alpha":   {Server: "alpha", Tools: 2, Bytes: n("a1", "a2")},
		"beta-2":  {Server: "beta-2", Tools: 1, Bytes: n("b")},
		"other":   {Server: "other", Tools: 6, Bytes: n("solo", "empty", "four", "ctrl", "utf", "long")},
		long[:64]: {Server: long[:64], Tools: 1, Bytes: n("edge")},
	}
	if len(e.MCPServers) != len(want) {
		t.Fatalf("groups %+v", e.MCPServers)
	}
	for i, g := range e.MCPServers {
		if w, ok := want[g.Server]; !ok || w != g {
			t.Errorf("group %+v, want %+v", g, w)
		}
		if i > 0 && e.MCPServers[i-1].Bytes < g.Bytes {
			t.Errorf("not largest first: %+v", e.MCPServers)
		}
	}
	if got := e.Attrs.Ints[keyMcpToolDefsBytes]; got != groupSum(e.MCPServers) {
		t.Errorf("mcpToolDefsBytes %d, groups sum to %d", got, groupSum(e.MCPServers))
	}
	b, err := json.Marshal(e.MCPServers)
	if err != nil {
		t.Fatal(err)
	}
	all := string(b) + e.Summary + e.Text + fmt.Sprint(e.Attrs.Strings)
	for _, secret := range []string{"TOOLSECRET", "DESCSECRET", "SCHEMASECRET", "run", "solo", "Bash", "\x01", "ä"} {
		if strings.Contains(all, secret) {
			t.Errorf("the event holds %q", secret)
		}
	}
}

// Security: 500 servers in one request give 32 groups, the largest first,
// and the rest summed into other; the sum is kept.
func TestMCPServerGroupsAreCapped(t *testing.T) {
	var list []string
	var total int64
	for i := 0; i < 500; i++ {
		d := fmt.Sprintf(`{"name":"mcp__s%03d__t","pad":%q}`, i, strings.Repeat("p", i))
		list = append(list, d)
		total += int64(len(d))
	}
	e := mcpEvent(t, list)
	if len(e.MCPServers) != wire.MaxMCPServers {
		t.Fatalf("%d groups", len(e.MCPServers))
	}
	// other sums the 469 smallest and is the largest; the named ones follow,
	// largest first.
	if e.MCPServers[0].Server != "other" || e.MCPServers[1].Server != "s499" || e.MCPServers[31].Server != "s469" {
		t.Errorf("order %+v", e.MCPServers)
	}
	var other wire.MCPServer
	for _, g := range e.MCPServers {
		if g.Server == "other" {
			other = g
		}
	}
	if other.Tools != 500-31 {
		t.Errorf("other %+v", other)
	}
	if groupSum(e.MCPServers) != total || e.Attrs.Ints[keyMcpToolDefsBytes] != total {
		t.Errorf("sum %d, size %d, want %d", groupSum(e.MCPServers), e.Attrs.Ints[keyMcpToolDefsBytes], total)
	}
}

// Security: more distinct servers than the decoder tracks go to other, so a
// request of many tiny definitions holds a bounded map; the sum is kept.
func TestMCPServerGroupsTrackedBound(t *testing.T) {
	s := &reqSizes{}
	for i := 0; i < 3*maxMCPTracked; i++ {
		s.add(&s.mcpTools, 10)
		s.mcpGroup(fmt.Sprintf("s%d", i), 10)
	}
	if len(s.mcp) > maxMCPTracked+1 {
		t.Fatalf("%d groups held", len(s.mcp))
	}
	out := s.mcpServers()
	if len(out) != wire.MaxMCPServers || groupSum(out) != s.mcpTools {
		t.Fatalf("%d groups, sum %d, want %d", len(out), groupSum(out), s.mcpTools)
	}
}

// A request with no tools, or with no MCP tool, gives no groups; bad sizes
// give no groups either.
func TestMCPServerGroupsAbsent(t *testing.T) {
	for name, tools := range map[string][]string{
		"no tools":  nil,
		"no mcp":    {`{"name":"Bash"}`},
		"near miss": {`{"name":"mcp_x"}`, `{"name":"MCP__x"}`},
	} {
		if e := mcpEvent(t, tools); e.MCPServers != nil {
			t.Errorf("%s: groups %+v", name, e.MCPServers)
		}
	}
	h := newHarness(t)
	body := `{"model":"m","messages":[{"role":"user","content":"hi"}]}`
	if e := contextEvent(t, h.exchange(Info{}, []byte(body), 200, "application/json", emptyAnswer, 0)); e.MCPServers != nil {
		t.Errorf("groups %+v", e.MCPServers)
	}
	s := &reqSizes{}
	s.add(&s.mcpTools, 5)
	s.mcpGroup("a", 5)
	s.bad = true
	if s.mcpServers() != nil {
		t.Error("bad sizes gave groups")
	}
}

// Security: a body that is not valid JSON still gives what it gave before:
// no context event and one unrecognized note, with or without a class.
func TestRequestClassWithAnInvalidBody(t *testing.T) {
	for _, body := range []string{`{"tools":[{"name":"mcp__a__b"}],"messages":[`, `not json`} {
		h := newHarness(t)
		evs := h.exchange(Info{RequestClass: "main"}, []byte(body), 200, "application/json", emptyAnswer, 0)
		for _, e := range evs {
			if e.Kind == wire.EventKindContext {
				t.Fatalf("context event from %q", body)
			}
		}
		unrecognized(t, evs)
	}
}

func effortOf(t *testing.T, body string) (string, bool) {
	t.Helper()
	h := newHarness(t)
	e := contextEvent(t, h.exchange(Info{}, []byte(body), 200, "application/json", emptyAnswer, 0))
	if err := e.Validate(); err != nil {
		t.Fatal(err)
	}
	v, ok := e.Attrs.Strings["effort"]
	return v, ok
}

// Security: only output_config.effort with one of the five levels reaches
// the event; any other value, shape or place gives no key.
func TestRequestEffortOnTheContextEvent(t *testing.T) {
	msgs := `"messages":[{"role":"user","content":"hi"}]`
	for _, level := range []string{"low", "medium", "high", "xhigh", "max"} {
		body := `{"model":"m","output_config":{"format":null,"effort":"` + level + `"},` + msgs + `}`
		if v, ok := effortOf(t, body); !ok || v != level {
			t.Errorf("%s gave %q %v", level, v, ok)
		}
	}
	bad := []string{
		`{"model":"m",` + msgs + `}`,
		`{"model":"m","output_config":{"effort":"High"},` + msgs + `}`,
		`{"model":"m","output_config":{"effort":"SECRET"},` + msgs + `}`,
		`{"model":"m","output_config":{"effort":1},` + msgs + `}`,
		`{"model":"m","output_config":"high",` + msgs + `}`,
		`{"model":"m","effort":"high",` + msgs + `}`,
		`{"model":"m","output_config":{"effort":"` + strings.Repeat("h", 100) + `"},` + msgs + `}`,
	}
	for _, body := range bad {
		if v, ok := effortOf(t, body); ok {
			t.Errorf("%.60s gave %q", body, v)
		}
	}
}
