package proto

import (
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

// Guest protocol 11 (shared folder plan, task W1): filesystemMode "direct",
// protectedPaths in configureRun and the access kind "path". The fixtures of
// gen_direct_fixtures.py carry one case for each refusal that fits; the tests
// here add the checks of what the code writes and the access kind.

func directRun(paths []string) ConfigureRun {
	return runWith(func(r *ConfigureRun) {
		r.FilesystemMode = FilesystemModeDirect
		r.VMLocalFolders = []string{}
		r.ProtectedPaths = paths
	})
}

// directExpectedValues are the value cases of gen_direct_fixtures.py; the
// Swift side has GuestFixtures.directExpected.
func directExpectedValues() map[string]Message {
	maxPaths := []string{}
	for i := range 63 {
		maxPaths = append(maxPaths, fmt.Sprintf("p%02d", i))
	}
	maxPaths = append(maxPaths, strings.Repeat("q", ProtectedPathBytes))
	return map[string]Message{
		"configure-run-direct":              directRun(nil),
		"configure-run-protected-paths":     directRun([]string{".git/hooks", ".claude", ".envrc"}),
		"configure-run-protected-paths-max": directRun(maxPaths),
	}
}

func TestDirectConfigureRunRoundTrip(t *testing.T) {
	for name, m := range directExpectedValues() {
		out, err := Marshal(m)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		run := m.(ConfigureRun)
		if has := strings.Contains(string(out), `"protectedPaths"`); has != (len(run.ProtectedPaths) > 0) {
			t.Fatalf("%s: protectedPaths on the wire is %v for %d entries", name, has, len(run.ProtectedPaths))
		}
		back, err := DecodeHostControl(out)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if !reflect.DeepEqual(back, HostControl(run)) {
			t.Fatalf("%s: %#v decodes back as %#v", name, run, back)
		}
	}
	// An isolated run with no protected path stays as before protocol 11.
	if out, err := Marshal(baseConfigureRun()); err != nil || strings.Contains(string(out), "protectedPaths") {
		t.Fatalf("isolated run: %s, %v", out, err)
	}
}

// Every rule of protectedPaths, refused by Validate and by Marshal.
func TestProtectedPathsRefusals(t *testing.T) {
	tooMany := []string{}
	for i := range MaxProtectedPaths + 1 {
		tooMany = append(tooMany, fmt.Sprintf("p%02d", i))
	}
	cases := map[string]ConfigureRun{
		"on an isolated run": runWith(func(r *ConfigureRun) { r.ProtectedPaths = []string{".envrc"} }),
		"an unknown mode":    runWith(func(r *ConfigureRun) { r.FilesystemMode = "shared" }),
		"VM-local folders":   runWith(func(r *ConfigureRun) { r.FilesystemMode = FilesystemModeDirect }),
		"65 entries":         directRun(tooMany),
		"256 bytes":          directRun([]string{strings.Repeat("q", ProtectedPathBytes+1)}),
		"256 bytes of UTF-8": directRun([]string{strings.Repeat("é", 128)}),
		"empty":              directRun([]string{""}),
		"absolute":           directRun([]string{"/etc/passwd"}),
		"the root":           directRun([]string{"/"}),
		".":                  directRun([]string{"."}),
		"..":                 directRun([]string{".."}),
		"inner ..":           directRun([]string{".git/../../etc"}),
		"inner .":            directRun([]string{".git/./hooks"}),
		"empty component":    directRun([]string{".git//hooks"}),
		"trailing slash":     directRun([]string{".git/hooks/"}),
		"NUL":                directRun([]string{".env\x00rc"}),
		"line feed":          directRun([]string{".env\nrc"}),
		"tab":                directRun([]string{".env\trc"}),
		"DEL":                directRun([]string{".env\x7frc"}),
		"C1":                 directRun([]string{".env\u0085rc"}),
		"twice":              directRun([]string{".envrc", ".claude", ".envrc"}),
	}
	for name, m := range cases {
		refusedMessage(t, m, name)
	}
	// The limits themselves are accepted.
	limit := directRun([]string{strings.Repeat("q", ProtectedPathBytes), "a/b c/é"})
	if err := limit.Validate(); err != nil {
		t.Fatalf("a path of %d bytes: %v", ProtectedPathBytes, err)
	}
}

// A present but empty list is refused on decode, so the wire has one form.
func TestProtectedPathsPresentButEmpty(t *testing.T) {
	out, err := Marshal(directRun([]string{".envrc"}))
	if err != nil {
		t.Fatal(err)
	}
	empty := strings.Replace(string(out), `"protectedPaths":[".envrc"]`, `"protectedPaths":[]`, 1)
	if _, err := DecodeHostControl([]byte(empty)); err == nil {
		t.Fatal("an empty protectedPaths was accepted")
	}
}

// The worst case of configureRun with protected paths at their limits on
// top of every other field at its limit still fits one frame.
func TestTheWorstCaseConfigureRunWithProtectedPaths(t *testing.T) {
	quote := `"`
	m := baseConfigureRun()
	m.FilesystemMode = FilesystemModeDirect
	m.MountPath = "/" + strings.Repeat("a", PathBytes-1)
	m.WorkingFolder = m.MountPath
	m.GuestUser.Home = "/" + strings.Repeat(quote, PathBytes-1)
	m.Environment = map[string]string{}
	for i := range EnvironmentEntries {
		m.Environment[strings.Repeat("A", 126)+fmt.Sprintf("%02d", i)] = strings.Repeat(quote, EnvironmentValueBytes)
	}
	m.Argv = nil
	for range ArgvEntries {
		m.Argv = append(m.Argv, strings.Repeat("\n", ArgumentBytes))
	}
	m.CACertificate = strings.Repeat("\x01", CACertificateBytes)
	// A direct run has no VM-local folders, which leaves room for the
	// protected paths.
	m.VMLocalFolders = []string{}
	m.HomeFiles = nil
	for i := range HomeFiles {
		m.HomeFiles = append(m.HomeFiles, HomeFile{
			Path: fmt.Sprintf("%02d", i) + strings.Repeat(quote, 510), Mode: "0600",
			Data: make([]byte, HomeFilesBytes/HomeFiles),
		})
	}
	for i := range SystemFiles {
		m.SystemFiles = append(m.SystemFiles, SystemFile{
			Path: fmt.Sprintf("/etc/%d", i) + strings.Repeat(quote, SystemFilePathBytes-6), Mode: "0600",
			Data: make([]byte, SystemFilesBytes/SystemFiles),
		})
	}
	for i := range ContextFiles {
		m.ContextFiles = append(m.ContextFiles, ContextFile{
			ID: fmt.Sprintf("%02d", i) + strings.Repeat("a", ContextIDBytes-2), Base: ContextBaseWorkspace,
			Path: fmt.Sprintf("%02d", i) + strings.Repeat(quote, RelativePathBytes-2), Folder: true,
		})
	}
	for i := range MaxProtectedPaths {
		m.ProtectedPaths = append(m.ProtectedPaths, fmt.Sprintf("%02d", i)+strings.Repeat(quote, ProtectedPathBytes-2))
	}
	payload, err := Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	if len(payload) > MaxPayload-MessageRoom {
		t.Errorf("worst case is %d bytes, more than %d", len(payload), MaxPayload-MessageRoom)
	}
	if _, err := MarshalFrame(m); err != nil {
		t.Errorf("worst case: %v", err)
	}
}

func TestPathAccessKind(t *testing.T) {
	if !IsAccessKind(AccessKindPath) || AccessKindPath != "path" {
		t.Fatal("path is not an access kind")
	}
	if IsAccessKind("ssh") {
		t.Fatal("ssh is an access kind of the guest")
	}
	good := AccessRequest{ID: accessID, Kind: AccessKindPath, Target: ".git/hooks/pre-commit", Reason: "install the hook"}
	if err := good.Validate(); err != nil {
		t.Fatalf("a path request: %v", err)
	}
	out, err := Marshal(good)
	if err != nil {
		t.Fatal(err)
	}
	want := `{"id":"` + accessID + `","kind":"path","port":0,"reason":"install the hook","target":".git/hooks/pre-commit","type":"accessRequest"}`
	if string(out) != want {
		t.Fatalf("encoded %s", out)
	}
	line, err := DecodeAccessLine([]byte(`{"kind":"path","target":".claude/settings.json","reason":"edit"}`))
	if err != nil || line.Kind != AccessKindPath || line.Target != ".claude/settings.json" {
		t.Fatalf("line: %+v, %v", line, err)
	}
	if err := (AccessRequest{ID: "a", Kind: "path", Target: strings.Repeat("a", AccessTargetBytes)}).Validate(); err != nil {
		t.Fatalf("a target of %d bytes: %v", AccessTargetBytes, err)
	}
}

// Every rule of a path request's target, on the frame and on the access
// socket's line.
func TestPathAccessRefusals(t *testing.T) {
	targets := map[string]string{
		"empty":           "",
		"absolute":        "/etc/passwd",
		".":               ".",
		"..":              "..",
		"inner ..":        ".git/../../etc",
		"leading ./":      "./.envrc",
		"empty component": ".git//hooks",
		"trailing slash":  ".git/hooks/",
		"NUL":             ".env\x00rc",
		"line feed":       ".env\nrc",
		"C1":              ".env\u0085rc",
		"1025 bytes":      strings.Repeat("a", AccessTargetBytes+1),
	}
	for name, target := range targets {
		m := AccessRequest{ID: "a", Kind: AccessKindPath, Target: target}
		var me *MessageError
		// The frame to the host may carry a clean absolute path (a Desktop
		// folder, desktop SSH plan 9.4); the agent's line may not.
		if err := m.Validate(); name != "absolute" && !errors.As(err, &me) {
			t.Errorf("%s: Validate gave %v", name, err)
		}
		quoted, _ := json.Marshal(target)
		line := `{"kind":"path","target":` + string(quoted) + `}`
		if _, err := DecodeAccessLine([]byte(line)); err == nil {
			t.Errorf("%s: the access line was accepted", name)
		}
	}
	if err := (AccessRequest{ID: "a", Kind: AccessKindPath, Target: ".envrc", Port: 22}).Validate(); err == nil {
		t.Error("a path request with a port was accepted")
	}
	if _, err := DecodeAccessLine([]byte(`{"kind":"path","target":".envrc","port":22}`)); err == nil {
		t.Error("a path line with a port was accepted")
	}
	if _, err := DecodeAccessLine([]byte(`{"kind":"path","target":".envrc","argv":["x"]}`)); err == nil {
		t.Error("a path line with argv was accepted")
	}
	if err := (AccessRequest{ID: "a", Kind: AccessKindPath, Target: ".envrc", FullRoot: true}).Validate(); err == nil {
		t.Error("a path request with fullRoot was accepted")
	}
}
