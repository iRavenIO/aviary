//go:build unix

package main

import (
	"bufio"
	"bytes"
	"github.com/iRavenIO/aviary/gateway/internal/nodump"
	"io"
	"io/fs"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/gateway/internal/inject"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// A stand-in value, never a key.
const givenMarker = "STANDIN-KEY-9d41c7"

func put(t *testing.T, path, value string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(value), 0o600); err != nil {
		t.Fatal(err)
	}
}

func link(t *testing.T, to, path string) {
	t.Helper()
	if err := os.Symlink(to, path); err != nil {
		t.Fatal(err)
	}
}

// TestReadGiven reads a folder laid out as a mounted Secret is: each name is
// a link through ..data into a folder of one moment.
func TestReadGiven(t *testing.T) {
	dir := t.TempDir()
	moment := "..2026_01_02_03_04_05.123"
	if err := os.Mkdir(filepath.Join(dir, moment), 0o700); err != nil {
		t.Fatal(err)
	}
	link(t, moment, filepath.Join(dir, "..data"))
	for name, value := range map[string]string{"model": givenMarker, "git-2": "other", cloneFile: "kim:token"} {
		put(t, filepath.Join(dir, moment, name), value)
		link(t, filepath.Join("..data", name), filepath.Join(dir, name))
	}
	var cfg inject.Config
	if err := readPod(dir, &cfg); err != nil {
		t.Fatal(err)
	}
	if len(cfg.Given) != 2 || string(cfg.Given["model"]) != givenMarker || string(cfg.Given["git-2"]) != "other" {
		t.Fatalf("%d values", len(cfg.Given))
	}
	if string(cfg.CloneLogin) != "kim:token" {
		t.Fatal("the login of the clone is not read")
	}
}

func TestReadGivenRefused(t *testing.T) {
	cases := map[string]func(t *testing.T, dir string){
		"upper case":        func(t *testing.T, d string) { put(t, filepath.Join(d, "Model"), givenMarker) },
		"a point":           func(t *testing.T, d string) { put(t, filepath.Join(d, "model.key"), givenMarker) },
		"a leading point":   func(t *testing.T, d string) { put(t, filepath.Join(d, ".model"), givenMarker) },
		"two points inside": func(t *testing.T, d string) { put(t, filepath.Join(d, "a..b"), givenMarker) },
		"almost the clone":  func(t *testing.T, d string) { put(t, filepath.Join(d, cloneFile+"x"), givenMarker) },
		"an underscore":     func(t *testing.T, d string) { put(t, filepath.Join(d, "my_key"), givenMarker) },
		"a long name":       func(t *testing.T, d string) { put(t, filepath.Join(d, strings.Repeat("a", 65)), givenMarker) },
		"too large": func(t *testing.T, d string) {
			put(t, filepath.Join(d, "model"), strings.Repeat("a", wire.MaxCredentialBytes+1))
		},
		"a link to nothing": func(t *testing.T, d string) { link(t, "gone", filepath.Join(d, "model")) },
		"a folder": func(t *testing.T, d string) {
			if err := os.Mkdir(filepath.Join(d, "model"), 0o700); err != nil {
				t.Fatal(err)
			}
		},
		"a pipe": func(t *testing.T, d string) {
			if err := syscall.Mkfifo(filepath.Join(d, "model"), 0o600); err != nil {
				t.Fatal(err)
			}
		},
		"too many": func(t *testing.T, d string) {
			for i := 0; i <= wire.MaxCredentials; i++ {
				put(t, filepath.Join(d, "m"+strconv.Itoa(i)), givenMarker)
			}
		},
		"no folder": func(t *testing.T, d string) {
			if err := os.Remove(d); err != nil {
				t.Fatal(err)
			}
		},
	}
	for name, lay := range cases {
		t.Run(name, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "given")
			if err := os.Mkdir(dir, 0o700); err != nil {
				t.Fatal(err)
			}
			lay(t, dir)
			done := make(chan error, 1)
			go func() { _, err := readGiven(dir); done <- err }()
			select {
			case err := <-done:
				if err == nil {
					t.Fatal("accepted")
				}
				if strings.Contains(err.Error(), "STANDIN") {
					t.Fatal("the error holds a value")
				}
			case <-time.After(5 * time.Second):
				t.Fatal("the read did not end")
			}
		})
	}
}

// helper runs this test binary again as the process under test.
func helper(t *testing.T, what, dir string, env ...string) *exec.Cmd {
	t.Helper()
	cmd := exec.Command(os.Args[0], "-test.run=^TestProcess$")
	cmd.Dir = t.TempDir()
	cmd.Env = append(append(os.Environ(), "AV_TEST_DO="+what, "AV_TEST_GIVEN="+dir), env...)
	return cmd
}

// TestProcess is not a test: it is the process of the two tests below.
func TestProcess(t *testing.T) {
	dir := os.Getenv("AV_TEST_GIVEN")
	switch os.Getenv("AV_TEST_DO") {
	case "serve":
		// A core file may be written when the injector starts.
		var core syscall.Rlimit
		if err := syscall.Getrlimit(syscall.RLIMIT_CORE, &core); err != nil {
			os.Exit(3)
		}
		core.Cur = min(core.Max, 1<<20)
		if err := syscall.Setrlimit(syscall.RLIMIT_CORE, &core); err != nil || core.Cur == 0 {
			os.Exit(3)
		}
		o, err := parse([]string{"--pair-dir", dir, "--keeper-uid", "4001", "--proxy-uid", "4002",
			"--run-id", "r", "--given", dir}, io.Discard)
		if err != nil {
			os.Exit(4)
		}
		// The bad file in the folder ends the start.
		if _, err := serve(o, slog.New(slog.DiscardHandler), nil, inject.New); err == nil {
			os.Exit(5)
		}
		if err := syscall.Getrlimit(syscall.RLIMIT_CORE, &core); err != nil {
			os.Exit(3)
		}
		_, _ = os.Stdout.WriteString("core " + strconv.FormatUint(uint64(core.Cur), 10) + " " + strconv.FormatUint(uint64(core.Max), 10) + "\n")
		os.Exit(0)
	case "hold":
		if err := nodump.Set(); err != nil {
			os.Exit(3)
		}
		var cfg inject.Config
		if err := readPod(dir, &cfg); err != nil || len(cfg.Given["model"]) == 0 {
			os.Exit(4)
		}
		_, _ = os.Stdout.WriteString("held\n")
		time.Sleep(time.Minute)
		runtime.KeepAlive(cfg)
		os.Exit(5)
	}
}

// TestNoCoreFile: the start of a pod's injector turns core files off before it
// reads a file, also when the read fails.
func TestNoCoreFile(t *testing.T) {
	dir := t.TempDir()
	put(t, filepath.Join(dir, "Bad"), givenMarker)
	out, err := helper(t, "serve", dir).CombinedOutput()
	if err != nil || !strings.Contains(string(out), "core 0 0\n") {
		t.Fatalf("%v: %s", err, out)
	}
}

// TestAbortWithAKey: an injector that aborts with a value in memory writes
// neither the value nor a core file.
func TestAbortWithAKey(t *testing.T) {
	dir := t.TempDir()
	put(t, filepath.Join(dir, "model"), givenMarker)
	cmd := helper(t, "hold", dir, "GOTRACEBACK=crash")
	var errOut bytes.Buffer
	cmd.Stderr = &errOut
	pipe, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cmd.Process.Kill() }()
	r := bufio.NewReader(pipe)
	if line, err := r.ReadString('\n'); line != "held\n" {
		t.Fatalf("%q %v", line, err)
	}
	if err := cmd.Process.Signal(syscall.SIGABRT); err != nil {
		t.Fatal(err)
	}
	rest, _ := io.ReadAll(r)
	if err := cmd.Wait(); err == nil {
		t.Fatal("it did not abort")
	}
	if ws, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && ws.CoreDump() {
		t.Error("a core was dumped")
	}
	if all := string(rest) + errOut.String(); !strings.Contains(all, "goroutine") || strings.Contains(all, "STANDIN") {
		t.Errorf("no dump of the stacks, or the value in it")
	}
	err = filepath.WalkDir(cmd.Dir, func(path string, d fs.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			t.Errorf("a file was left: %s", path)
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
}
