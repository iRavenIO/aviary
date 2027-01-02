package run

import (
	"bytes"
	"crypto/sha512"
	"encoding/hex"
	"encoding/json"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"reflect"
	"slices"
	"strings"
	"testing"
)

func TestCopyIsUpToDate(t *testing.T) {
	src, err := os.ReadFile("../../api/run/v1/openapi.yaml")
	if err != nil {
		t.Fatal(err)
	}
	if s := sha512.Sum384(src); hex.EncodeToString(s[:]) != api().Source {
		t.Error("api.json is not made from the present openapi.yaml: run make_api.py")
	}
}

func TestMovesAreThoseOfTheContract(t *testing.T) {
	pairs := func(add func(func(from, to string))) []string {
		var out []string
		add(func(from, to string) {
			if p := from + " to " + to; !slices.Contains(out, p) {
				out = append(out, p)
			}
		})
		slices.Sort(out)
		return out
	}
	want := pairs(func(add func(string, string)) {
		for _, m := range api().API.Moves {
			add(m.From, m.To)
		}
	})
	got := pairs(func(add func(string, string)) {
		for _, m := range Moves {
			add(string(m.From), string(m.To))
		}
	})
	if !slices.Equal(got, want) {
		t.Errorf("moves\n%v\ncontract\n%v", got, want)
	}
	seen := map[Move]bool{}
	for _, m := range Moves {
		k := Move{From: m.From, On: m.On}
		if seen[k] {
			t.Errorf("two moves from %s on %s", m.From, m.On)
		}
		seen[k] = true
		if m.From.Ended() {
			t.Errorf("a move out of %s", m.From)
		}
		if !m.To.Ended() && m.To != Running && m.On != Stopped {
			if _, ok := Next(m.To, Stopped); !ok && m.To != Ending {
				t.Errorf("%s cannot be stopped", m.To)
			}
		}
	}
	for name, s := range api().API.States {
		if State(name).Ended() != s.Ended {
			t.Errorf("%s: ended differs", name)
		}
	}
}

// constants returns the values of every constant of a type in a file of this package.
func constants(t *testing.T, file, typ string) []string {
	f, err := parser.ParseFile(token.NewFileSet(), file, nil, 0)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	ast.Inspect(f, func(n ast.Node) bool {
		v, ok := n.(*ast.ValueSpec)
		if !ok {
			return true
		}
		if id, ok := v.Type.(*ast.Ident); ok && id.Name == typ {
			out = append(out, strings.Trim(v.Values[0].(*ast.BasicLit).Value, `"`))
		}
		return true
	})
	slices.Sort(out)
	return out
}

func TestWordsAreThoseOfTheContract(t *testing.T) {
	enum := func(name string) []string {
		var out []string
		for _, v := range api().API.Components.Schemas[name].(map[string]any)["enum"].([]any) {
			out = append(out, v.(string))
		}
		slices.Sort(out)
		return out
	}
	for _, c := range []struct{ file, typ, schema string }{
		{"states.go", "State", "RunState"}, {"states.go", "EndReason", "EndReason"}, {"fault.go", "Code", "ErrorCode"},
		{"types.go", "InputName", "InputName"}, {"types.go", "PartName", "ResultPartName"},
	} {
		if got, want := constants(t, c.file, c.typ), enum(c.schema); !slices.Equal(got, want) {
			t.Errorf("%s\n%v\ncontract\n%v", c.typ, got, want)
		}
	}
}

// objects are the schemas of objects, and the type for each.
var objects = map[string]any{
	"RunRequest": Request{}, "CommandProgram": Program{}, "AgentProgram": Program{}, "Inputs": Inputs{},
	"UploadedFiles": FilesInput{}, "ClonedFiles": FilesInput{}, "PromptInput": PromptInput{},
	"EnvironmentInput": EnvironmentInput{}, "InputStatus": InputStatus{}, "KubernetesSecretKey": KubernetesSecretKey{},
	"SecretRequest": SecretRequest{}, "SlotUse": SecretUse{}, "HeaderUse": SecretUse{}, "SecretStatus": SecretStatus{},
	"SealingKey": SealingKey{}, "SealedSecret": SealedSecret{}, "ResultRequest": ResultRequest{}, "LineRequest": LineRequest{}, "Actor": Actor{},
	"LogHead": LogHead{}, "PolicyRef": PolicyRef{}, "Run": Run{}, "Failure": Failure{}, "Exec": Exec{},
	"ExecEnd": ExecEnd{}, "StreamTotal": StreamTotal{}, "TerminalSize": TerminalSize{}, "MovedFile": MovedFile{},
	"Control": Control{}, "AccessRequest": AccessRequest{}, "EventPage": EventPage{}, "Result": Result{},
	"Verdict": Verdict{}, "Place": Place{}, "Offer": Offer{}, "Error": ErrorBody{}, "AttachedFrame": AttachedFrame{},
	"StateEvent": StateEvent{},
}

func TestTypesAreThoseOfTheContract(t *testing.T) {
	for name, s := range api().API.Components.Schemas {
		m := s.(map[string]any)
		if _, isObject := m["properties"]; !isObject {
			continue
		}
		v, ok := objects[name]
		if !ok {
			t.Errorf("no type for %s", name)
			continue
		}
		compare(t, name, m, reflect.TypeOf(v))
	}
	for name, v := range map[string]any{"TextInput": TextInput{}, "ExecRequest": ExecRequest{}} {
		for _, form := range api().API.Components.Schemas[name].(map[string]any)["oneOf"].([]any) {
			compare(t, name, form.(map[string]any), reflect.TypeOf(v))
		}
	}
}

func resolve(s map[string]any) map[string]any {
	if r, ok := s["$ref"].(string); ok {
		return resolve(api().API.Components.Schemas[strings.TrimPrefix(r, "#/components/schemas/")].(map[string]any))
	}
	return s
}

func compare(t *testing.T, at string, schema map[string]any, typ reflect.Type) {
	t.Helper()
	for typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	props, _ := schema["properties"].(map[string]any)
	required, _ := schema["required"].([]any)
	have := map[string]reflect.StructField{}
	for i := range typ.NumField() {
		tag := typ.Field(i).Tag.Get("json")
		name, _, _ := strings.Cut(tag, ",")
		if name == "-" {
			continue // it never leaves the program
		}
		have[name] = typ.Field(i)
	}
	for name, p := range props {
		f, ok := have[name]
		if !ok {
			t.Errorf("%s: %s has no member %s", at, typ, name)
			continue
		}
		delete(have, name)
		ps, ok := p.(map[string]any)
		if !ok {
			continue
		}
		always := !strings.Contains(f.Tag.Get("json"), ",omit")
		// A type that serves several forms leaves out what another form does not have.
		if want := slices.Contains(required, any(name)); want && !always && forms[typ] == 0 {
			t.Errorf("%s.%s is always there and %s can leave it out", at, name, typ)
		} else if !want && always {
			t.Errorf("%s.%s can be missing and %s always writes it", at, name, typ)
		}
		sameType(t, at+"."+name, resolve(ps), f.Type)
	}
	if forms[typ] == 0 && len(have) > 0 {
		t.Errorf("%s: %s has members the contract does not know: %v", at, typ, have)
	}
}

// forms are the types that serve more than one schema.
var forms = map[reflect.Type]int{
	reflect.TypeFor[Program](): 2, reflect.TypeFor[FilesInput](): 2, reflect.TypeFor[TextInput](): 2,
	reflect.TypeFor[SecretUse](): 2, reflect.TypeFor[ExecRequest](): 2,
}

func sameType(t *testing.T, at string, s map[string]any, typ reflect.Type) {
	t.Helper()
	if typ == reflect.TypeFor[Time]() {
		if s["pattern"] != api().API.Components.Schemas["Time"].(map[string]any)["pattern"] {
			t.Errorf("%s is no time", at)
		}
		return
	}
	for typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}
	var want []reflect.Kind
	switch s["type"] {
	case "string":
		want = []reflect.Kind{reflect.String}
	case "integer":
		want = []reflect.Kind{reflect.Int, reflect.Int64}
	case "boolean":
		want = []reflect.Kind{reflect.Bool}
	case "array":
		want = []reflect.Kind{reflect.Slice}
	case "object":
		want = []reflect.Kind{reflect.Struct, reflect.Map}
	default:
		return // several forms, or a number or null
	}
	if !slices.Contains(want, typ.Kind()) {
		t.Errorf("%s is a %v and the type has %s", at, s["type"], typ)
		return
	}
	if _, inline := s["properties"]; inline && typ.Kind() == reflect.Struct {
		compare(t, at, s, typ)
	}
	if items, ok := s["items"].(map[string]any); ok {
		sameType(t, at+"[]", resolve(items), typ.Elem())
	}
}

// Every keyword of every schema is one the validator knows, with every sort of value.
func TestValidatorKnowsEverySchema(t *testing.T) {
	var walk func(s any)
	walk = func(s any) {
		m, ok := s.(map[string]any)
		if !ok {
			return
		}
		for _, v := range []any{nil, "x", true, json.Number("1"), []any{}, []any{"x"}, map[string]any{}} {
			_ = check(m, v, "")
		}
		for k, sub := range m {
			switch k {
			case "properties":
				for _, p := range sub.(map[string]any) {
					walk(p)
				}
			case "items", "if", "then", "else", "additionalProperties", "propertyNames":
				walk(sub)
			case "oneOf", "allOf":
				for _, p := range sub.([]any) {
					walk(p)
				}
			case "pattern":
				_ = matches(sub.(string), "x")
			}
		}
	}
	for _, s := range api().API.Components.Schemas {
		walk(s)
	}
}

// What a server answers in the examples of the contract goes through the types and comes out the same.
func TestExamplesGoThroughTheTypes(t *testing.T) {
	schemas := map[string]string{
		"createRun": "Run", "getRun": "Run", "stopRun": "Run", "extendRun": "Run", "getPlace": "Place",
		"getResult": "Result", "putInput": "InputStatus", "getInput": "InputStatus", "putSecret": "SecretStatus",
		"createExec": "Exec", "getExec": "Exec", "verifyRun": "Verdict", "listEvents": "EventPage",
	}
	n := 0
	for _, file := range []string{"command-run.json", "agent-run.json"} {
		b, err := os.ReadFile("../../api/run/v1/examples/" + file)
		if err != nil {
			t.Fatal(err)
		}
		var f struct {
			Exchanges []struct {
				Operation string
				Status    int
				Request   json.RawMessage
				Response  json.RawMessage
			}
		}
		if err := json.Unmarshal(b, &f); err != nil {
			t.Fatal(err)
		}
		for i, x := range f.Exchanges {
			if x.Operation == "createRun" && x.Status == 201 {
				if _, _, err := ParseRequest(x.Request); err != nil {
					t.Errorf("%s %d: %v", file, i, err)
				}
			}
			name := schemas[x.Operation]
			if x.Status >= 400 {
				name = "Error"
			}
			typ, ok := objects[name]
			if !ok || len(x.Response) == 0 {
				continue
			}
			n++
			v, err := parseStrict(x.Response)
			if err != nil {
				t.Fatal(err)
			}
			if bad := validate(name, v); bad != nil {
				t.Errorf("%s %d: %s: %s", file, i, bad.member, bad.why)
			}
			into := reflect.New(reflect.TypeOf(typ))
			if err := json.Unmarshal(x.Response, into.Interface()); err != nil {
				t.Errorf("%s %d: %v", file, i, err)
				continue
			}
			again, err := json.Marshal(into.Interface())
			if err != nil {
				t.Fatal(err)
			}
			back, _ := parseStrict(again)
			if !bytes.Equal(canonical(back), canonical(v)) {
				t.Errorf("%s %d (%s)\n%s\ncame out as\n%s", file, i, x.Operation, canonical(v), canonical(back))
			}
		}
	}
	if n < 10 {
		t.Errorf("only %d answers were looked at", n)
	}
}

func mustJSON(t *testing.T, v any) []byte {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}
