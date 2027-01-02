package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/files/live"
)

func TestARunWithALiveCopy(t *testing.T) {
	dir := t.TempDir()
	project, box := dir+"/project", dir+"/box"
	for _, d := range []string{project, box} {
		if err := os.Mkdir(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	write := func(name, text string) {
		t.Helper()
		if err := os.WriteFile(name, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write(project+"/a", "person")
	home, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}
	for name, o := range map[string]options{
		"no line":             {live: project},
		"files too":           {live: project, line: dir + "/x", files: "y"},
		"the home":            {live: home, line: dir + "/x"},
		"all of it":           {live: "/", line: dir + "/x"},
		"the line in it":      {live: project, line: project + "/x"},
		"a pattern of no use": {live: project, line: dir + "/x", leave: list{"[a"}},
		"only names":          {line: dir + "/x", leave: list{"a"}},
	} {
		if _, err := o.wantsLine(nil); err == nil {
			t.Error(name)
		}
	}
	o := options{live: project, line: dir + "/line", leave: list{"out"}, settings: list{`run.filesystem.mode="isolated"`}}
	if _, err := o.job([]string{"true"}); err == nil {
		t.Error("a live copy that is isolated")
	}
	o.settings = nil
	j, err := o.job([]string{"true"})
	if err != nil {
		t.Fatal(err)
	}
	if string(j.request.Settings["run.filesystem.mode"]) != `"direct"` || strings.Join(j.request.Line.Channels, " ") != "files" {
		t.Errorf("%+v", j.request)
	}
	if err := j.line.save(client.Created("run_01MBB9RJ00BAJ37A906N43DZ29", "sha384:x"), true); err != nil {
		t.Fatal(err)
	}
	kept, err := keptLine(o.line)
	if err != nil {
		t.Fatal(err)
	}

	var out, said bytes.Buffer
	c := &command{options: &options{}, screen: newScreen(&out, &said)}
	files := func(args ...string) int {
		t.Helper()
		out.Reset()
		code, err := c.files(t.Context(), append([]string{o.line}, args...))
		if err != nil {
			t.Log(err)
		}
		return code
	}
	if files() != exitUnavailable {
		t.Error("a state before the copy")
	}
	folder, whole, err := c.openFolder(t.Context(), kept, o.line)
	if err != nil {
		t.Fatal(err)
	}
	c.undo = true
	if files() != exitUnavailable {
		t.Error("undone while the line is held")
	}
	c.undo = false
	// One phase as the line would carry it.
	phase := func(phase string) {
		t.Helper()
		mac, run := net.Pipe()
		go func() { _ = live.Box{Dir: box, Phase: phase}.Serve(context.Background(), run) }()
		if err := folder.Serve(t.Context(), mac); err != nil {
			t.Fatal(err)
		}
	}
	phase(live.PhaseFirst)
	if whole() {
		t.Error("it is over already")
	}
	write(box+"/a", "run")
	write(box+"/\x1b[2Jb", "run")
	write(project+"/a", "person again")
	phase(live.PhaseLast)
	if !whole() {
		t.Error("it is not over")
	}
	if text := said.String(); strings.Count(text, "changed here and in the run") != 1 || strings.Contains(text, "\x1b") {
		t.Errorf("%q", text)
	}
	if err := folder.Close(); err != nil {
		t.Error(err)
	}
	c.json = true
	var s live.Status
	if files() != exitGood || json.Unmarshal(out.Bytes(), &s) != nil || len(s.Conflicts) != 1 {
		t.Errorf("%s", out.String())
	}
	c.json = false
	if files() != exitGood || !strings.Contains(out.String(), `"a"`) {
		t.Errorf("%s", out.String())
	}
	if files("a") != exitUsage {
		t.Error("paths without a choice")
	}
	if c.choose = "both"; files() != exitUsage {
		t.Error("a choice that is none")
	}
	if c.choose = "run"; files("a") != exitGood {
		t.Error("a choice")
	}
	c.choose, c.undo = "", true
	if files() != exitGood {
		t.Error("no undo")
	}
	if all, _ := filepath.Glob(project + "/*"); len(all) != 1 {
		t.Errorf("%q", all)
	}
}
