package events

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"testing"

	"github.com/iRavenIO/aviary/go/record"
)

type memSpool struct {
	data []byte
	kept map[string]bool
}

func (s *memSpool) Write(p []byte) (int, error) { s.data = append(s.data, p...); return len(p), nil }
func (s *memSpool) Keep(name, _ string) error {
	sum := sha256.Sum256(s.data)
	s.kept[name] = hex.EncodeToString(sum[:]) == name
	return nil
}
func (s *memSpool) Discard() { s.data = nil }

func canonical(t *testing.T, data []byte) string {
	t.Helper()
	value, err := record.ParsePlain(data, len(data))
	if err != nil {
		t.Fatal(err)
	}
	out, err := value.Canonical()
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

func readJSON(t *testing.T, name string, into any) {
	t.Helper()
	data, err := os.ReadFile("../../tests/fixtures/event-vectors/" + name)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, into); err != nil {
		t.Fatal(err)
	}
}

func TestSameRowsAsSwift(t *testing.T) {
	var cases []struct {
		Name       string
		KeepBodies bool
		Records    []struct{ Helper, Frame string }
	}
	var answers []struct {
		Name    string
		Dropped int
		Rows    []string
	}
	readJSON(t, "cases.json", &cases)
	readJSON(t, "rows.json", &answers)
	if len(cases) != len(answers) {
		t.Fatalf("%d cases, %d answers", len(cases), len(answers))
	}
	for i, one := range cases {
		t.Run(one.Name, func(t *testing.T) {
			kept := map[string]bool{}
			maker := NewMaker(func() Spool { return &memSpool{kept: kept} })
			maker.KeepBodies = one.KeepBodies
			var rows []Row
			for _, r := range one.Records {
				made, err := maker.Record(r.Helper, []byte(r.Frame))
				if err != nil {
					t.Fatal(err)
				}
				rows = append(rows, made...)
			}
			want := answers[i]
			if maker.Dropped() != want.Dropped {
				t.Errorf("dropped %d, Swift %d", maker.Dropped(), want.Dropped)
			}
			if len(rows) != len(want.Rows) {
				t.Fatalf("%d rows, Swift %d", len(rows), len(want.Rows))
			}
			for j, row := range rows {
				object := map[string]any{
					"ts": row.Ts, "kind": row.Kind, "source": row.Origin, "trust": row.Trust,
					"summary": row.Summary, "status": row.Outcome, "attrs": row.Attrs,
				}
				if row.EndTs != nil {
					object["endTs"] = *row.EndTs
				}
				if row.ToolUseID != "" {
					object["toolUseId"] = row.ToolUseID
				}
				if len(row.Blobs) > 0 {
					blobs := map[string]string{}
					for _, b := range row.Blobs {
						blobs[b.Part] = b.Name
						if ok, seen := kept[b.Name]; seen && !ok {
							t.Errorf("row %d: kept bytes do not have the name %s", j, b.Name)
						}
					}
					object["blobs"] = blobs
				}
				data, err := json.Marshal(object)
				if err != nil {
					t.Fatal(err)
				}
				if got, swift := canonical(t, data), canonical(t, []byte(want.Rows[j])); got != swift {
					t.Errorf("row %d:\n Go    %s\n Swift %s", j, got, swift)
				}
				if _, err := row.Event(); err != nil {
					t.Errorf("row %d: %v", j, err)
				}
			}
		})
	}
}

func TestRefused(t *testing.T) {
	maker := NewMaker(func() Spool { return &memSpool{kept: map[string]bool{}} })
	for name, c := range map[string][2]string{
		"step from the injector":   {Injector, `{"type":"event","body":{"kind":"user","origin":"request","status":"ok"}}`},
		"capture from the net":     {Netstack, `{"type":"capture","body":{}}`},
		"an alert written as step": {Proxy, `{"type":"event","body":{"kind":"alert","origin":"request","status":"ok"}}`},
		"a blocked step":           {Proxy, `{"type":"event","body":{"kind":"user","origin":"request","status":"blocked"}}`},
	} {
		if rows, err := maker.Record(c[0], []byte(c[1])); err == nil || len(rows) != 0 {
			t.Errorf("%s: taken", name)
		}
	}
}
