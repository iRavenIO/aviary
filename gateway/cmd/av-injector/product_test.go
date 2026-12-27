package main

// The guards of what the product links. This file has no build tag, so they
// run in every build and cannot vanish with one.

import (
	"go/build"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

const (
	module     = "github.com/iRavenIO/aviary/gateway"
	standInTag = "aviary_standin"
	standInPkg = module + "/internal/standin"
)

// linked returns every package of this module that a command links, read from
// the source files in this process. The test cache sees those reads, so a new
// import runs the test again; it does not see what a child `go list` reads.
func linked(t *testing.T, command string, tags ...string) map[string]bool {
	t.Helper()
	ctx := build.Default
	ctx.GOOS, ctx.GOARCH, ctx.BuildTags = "darwin", "arm64", tags
	seen := map[string]bool{}
	var walk func(pkg string)
	walk = func(pkg string) {
		if seen[pkg] {
			return
		}
		seen[pkg] = true
		dir := filepath.Join("..", "..", filepath.FromSlash(strings.TrimPrefix(pkg, module)))
		p, err := ctx.ImportDir(dir, 0)
		if err != nil {
			t.Fatalf("%s: %v", pkg, err)
		}
		for _, name := range p.Imports {
			if strings.HasPrefix(name, module+"/") {
				walk(name)
			}
		}
	}
	walk(module + "/cmd/" + command)
	return seen
}

// TestProductBuildHasNoStandIn: no command of the product links the stand-in
// model server; av-injector does with the tag aviary_standin.
func TestProductBuildHasNoStandIn(t *testing.T) {
	entries, err := os.ReadDir("..")
	if err != nil {
		t.Fatal(err)
	}
	commands := 0
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		commands++
		if linked(t, e.Name())[standInPkg] {
			t.Errorf("%s links the stand-in model server", e.Name())
		}
	}
	if commands < 4 {
		t.Errorf("only %d commands were looked at", commands)
	}
	own := linked(t, "av-injector")
	if !own[module+"/internal/inject"] {
		t.Error("the search does not find what av-injector links")
	}
	if !linked(t, "av-injector", standInTag)[standInPkg] {
		t.Error("the build of the integration runner does not link the stand-in")
	}
}

// TestNoTagFromGoflags: a tag in GOFLAGS, from the environment or `go env -w`,
// would turn every plain build into the runner's. The tag is given on the
// command line only.
func TestNoTagFromGoflags(t *testing.T) {
	flags := os.Getenv("GOFLAGS") // Read here too, so the test cache knows it.
	out, err := exec.Command("go", "env", "GOFLAGS").Output()
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(flags+string(out), standInTag) {
		t.Fatalf("GOFLAGS carries the tag %s", standInTag)
	}
}
