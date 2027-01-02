// Command aviary-guest is the guest agent of a Linux VM. It
// runs as root under systemd, grows the root disk, sets up Rosetta when the
// VM has its share, and serves the vsock channels that aviaryd connects to. A build VM runs provisioning steps; a run VM mounts the
// share and starts the agent as the unprivileged guest user.
package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"sync"
	"syscall"

	"github.com/iRavenIO/aviary/guest/linux/internal/agent"
	"github.com/iRavenIO/aviary/guest/linux/internal/browser"
	"github.com/iRavenIO/aviary/guest/linux/internal/clean"
	"github.com/iRavenIO/aviary/guest/linux/internal/clock"
	"github.com/iRavenIO/aviary/guest/linux/internal/disk"
	"github.com/iRavenIO/aviary/guest/linux/internal/health"
	"github.com/iRavenIO/aviary/guest/linux/internal/hook"
	"github.com/iRavenIO/aviary/guest/linux/internal/manifest"
	"github.com/iRavenIO/aviary/guest/linux/internal/pod"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/provision"
	"github.com/iRavenIO/aviary/guest/linux/internal/rosetta"
	runvm "github.com/iRavenIO/aviary/guest/linux/internal/run"
	"github.com/iRavenIO/aviary/guest/linux/internal/sift"
)

const name = "aviary-guest"

// version is stamped by the Makefile with -ldflags -X.
var version = "0.0.0"

// The vsock transport. useVsock sets both in a Linux build; in any other build
// they stay nil and the program says that it has no vsock listener. listen opens a
// listener on one guest port, and isHost accepts only the host's CID.
var (
	listen func(port uint32) (net.Listener, error)
	isHost func(net.Addr) bool
)

// ports are the guest ports served, all below 1024.
var ports = []uint32{proto.PortControl, proto.PortTerminal, proto.PortEvents, proto.PortBulk, proto.PortShell, proto.PortForward, proto.PortSSH, proto.PortBrowser}

// stdin is the input of a hook command. Tests replace it.
var stdin io.Reader = os.Stdin

// modeSocket is where the hook report-mode sends the mode. Tests replace it.
var modeSocket = hook.ModeSocket

// accessSocket and accessWait are where aviary-request connects and how long
// it waits for the answer. Tests replace them.
var (
	accessSocket = hook.AccessSocket
	accessWait   = hook.AccessWait
)

// requestCommand is the name of the link to this binary that the agent runs
// to ask for access. Run by that name, the
// binary is the sub-command "request".
const requestCommand = "aviary-request"

// requestLink is where the guest agent installs the link requestCommand, in
// the agent's PATH. /usr/local/bin.
const requestLink = "/usr/local/bin/" + requestCommand

// siftCommand is the name of the link to this binary that reads Sift's store.
// Run by that name, the binary is the sub-command "sift"; the link sits beside requestLink.
const (
	siftCommand = "aviary-sift"
	siftLink    = "/usr/local/bin/" + siftCommand
)

// siftDir is the store of Sift for the user running the binary. Tests replace it.
var siftDir = sift.DefaultDir

// prepare readies the system before the channels open. Tests replace it.
var prepare = prepareSystem

// rosettaFault is what setupRosetta found, for config. prepare runs before it.
var rosettaFault error

// root stands for "/" for every file the guest reads or changes.
const root = "/"

func banner() string {
	return name + " " + version
}

func run(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	switch {
	// A hook runs as the agent's user. It is matched first, before
	// the banner and before any root-only setup (vsock, disk, mounts).
	case len(args) == 2 && args[0] == "hook" && args[1] == "cap-output":
		return hook.CapOutput(stdin, stdout)
	// hook sift exits 0 for every outcome too, a bad level included.
	case len(args) >= 2 && args[0] == "hook" && args[1] == "sift":
		return hook.Sift(args[2:], stdin, stdout, siftDir())
	// sift is aviary-sift: it runs as the agent's user and reads its store.
	// hook sift-rewrite is the PreToolUse hook of Codex (wrap); it exits 0 for every outcome.
	case len(args) >= 2 && args[0] == "hook" && args[1] == "sift-rewrite":
		return hook.SiftRewrite(args[2:], stdin, stdout)
	// sift run starts the agent's command; it runs as the agent's user.
	case len(args) >= 2 && args[0] == "sift" && args[1] == "run":
		return sift.Run(args[2:], sift.RunOptions{Dir: siftDir(), Stdin: stdin, Stdout: stdout, Stderr: stderr})
	case len(args) >= 1 && args[0] == "sift":
		return sift.Recall(args[1:], siftDir(), stdout, stderr)
	case len(args) == 2 && args[0] == "hook" && args[1] == "cap-effort":
		return hook.CapEffort(stdin, stdout)
	case len(args) == 2 && args[0] == "hook" && args[1] == "read-gate":
		return hook.ReadGate(stdin, stdout)
	// report-mode exits 0 for every outcome, extra arguments too: a prompt
	// hook that exits 2 would block every prompt of the agent.
	case len(args) >= 2 && args[0] == "hook" && args[1] == "report-mode":
		return hook.ReportMode(stdin, modeSocket)
	// request is aviary-request: it runs as the agent's user, so it is
	// matched before any root-only setup too.
	case len(args) >= 1 && args[0] == "request":
		return hook.Request(args[1:], accessSocket, accessWait, stdout, stderr)
	// The child of a context read runs as the agent's user; it is
	// matched first for the same reason.
	case len(args) == 1 && args[0] == runvm.ContextCommand:
		return runvm.ServeContextRead(stdin, stdout)
	// The pod mode: four processes of this binary. They share nothing with the VM mode.
	case len(args) == 1 && args[0] == pod.InitCommand:
		return pod.Init(stderr)
	case len(args) == 1 && args[0] == pod.GuestCommand:
		return pod.RunGuest(version, stderr)
	case len(args) == 1 && args[0] == pod.LaunchCommand:
		return pod.Launch()
	case len(args) == 1 && args[0] == pod.FilesCommand:
		return pod.RunFiles(false)
	case len(args) == 2 && args[0] == pod.FilesCommand && args[1] == pod.FilesLive:
		return pod.RunFiles(true)
	case len(args) == 2 && args[0] == pod.ProbeCommand:
		return pod.Probe(pod.StateFolder, args[1], stderr)
	case len(args) == 1 && args[0] == "--version":
		_, _ = fmt.Fprintln(stdout, banner())
		return 0
	case len(args) > 0:
		_, _ = fmt.Fprintf(stderr, "usage: %s [--version | --pod | probe started|ready | hook cap-output | hook cap-effort | hook read-gate | hook sift --level cap|smart | hook sift-rewrite | hook report-mode | context-read | request | sift recall <id> | sift run -- program args]\n", name)
		return 2
	}
	_, _ = fmt.Fprintln(stdout, banner())
	if listen == nil || isHost == nil {
		_, _ = fmt.Fprintf(stderr, "%s: this build has no vsock listener\n", name)
		return 1
	}

	stopHealth := prepare(ctx, stdout)
	defer stopHealth()

	listeners := map[uint32]net.Listener{}
	closeAll := func() {
		for _, l := range listeners {
			_ = l.Close()
		}
	}
	for _, port := range ports {
		l, err := listen(port)
		if err != nil {
			closeAll()
			_, _ = fmt.Fprintf(stderr, "%s: cannot listen on vsock port %d: %v\n", name, port, err)
			return 1
		}
		listeners[port] = l
	}

	a, err := agent.New(config(stdout))
	if err != nil {
		closeAll()
		_, _ = fmt.Fprintf(stderr, "%s: %v\n", name, err)
		return 1
	}
	if err := a.Serve(ctx, listeners); err != nil {
		closeAll()
		_, _ = fmt.Fprintf(stderr, "%s: %v\n", name, err)
		return 1
	}
	return 0
}

// config wires the agent to the real system.
func config(console io.Writer) agent.Config {
	stdout := provision.Command{}
	ca := &provision.CA{Root: root, Runner: stdout}
	collector := &manifest.Collector{Root: root, Runner: stdout}
	cleaner := &clean.Cleaner{Root: root, Runner: stdout}
	network := &provision.Network{Root: root}
	var consoleMu sync.Mutex
	runner := runvm.New(runvm.NewSystem(func(format string, args ...any) {
		consoleMu.Lock()
		defer consoleMu.Unlock()
		_, _ = fmt.Fprintf(console, name+": "+format+"\n", args...)
	}))
	var web agent.Browser
	if runtime.GOOS == "linux" {
		// The agent browser. Only in the Linux
		// guest: a test of this package on the Mac opens no port 9222.
		web = browser.New(browser.Config{Logf: func(format string, args ...any) {
			consoleMu.Lock()
			defer consoleMu.Unlock()
			_, _ = fmt.Fprintf(console, name+": "+format+"\n", args...)
		}})
	}
	return agent.Config{
		Browser:      web,
		Run:          runner,
		RosettaFault: rosettaFault,
		Version:      version,
		Root:         root,
		IsHost:       isHost,
		Steps:        &provision.Runner{},
		InstallCA:    ca.Install,
		WaitNetwork:  network.Wait,
		Manifest: func(ctx context.Context) (proto.Manifest, error) {
			m, err := collector.Collect(ctx)
			if err != nil {
				return proto.Manifest{}, err
			}
			return agent.ManifestFrom(m), nil
		},
		Clean: func(ctx context.Context, projectPath string) error {
			_, err := cleaner.Clean(ctx, projectPath)
			return err
		},
		// Nothing else settles how the guest powers off: systemd does it, so
		// every unit stops in order and the file systems are synced.
		Poweroff: func(ctx context.Context) error {
			_, err := stdout.Run(ctx, "systemctl", "poweroff")
			return err
		},
		Log: console,
	}
}

// prepareSystem grows the root disk, sets up Rosetta when the
// VM has its share, keeps the clock equal to the Mac's
// and starts the health loop of guests built with
// the aviary_health tag (reports go to the console only).
// A failure is written to the console and the guest goes on: the host still
// needs the channels to learn what happened. It returns the health loop's
// stop function.
func prepareSystem(ctx context.Context, console io.Writer) func() {
	logf := func(format string, args ...any) {
		_, _ = fmt.Fprintf(console, name+": "+format+"\n", args...)
	}
	if err := installRequestLink(root, requestLink); err != nil {
		logf("cannot install %s: %v", requestCommand, err)
	}
	if err := installRequestLink(root, siftLink); err != nil {
		logf("cannot install %s: %v", siftCommand, err)
	}
	if res, err := disk.Grow(ctx, provision.Command{Combined: true}); err != nil {
		logf("cannot grow the root disk: %v", err)
	} else if res.Grown {
		logf("grew %s to fill the disk", res.Device)
	}
	if runtime.GOOS == "linux" {
		// A test of this package on the Mac must not touch the Mac's clock.
		go clock.Keep(ctx, logf)
	}
	setupRosetta(ctx, &rosetta.Setup{Root: root, Runner: provision.Command{}}, logf)
	stop, err := health.Start(ctx, health.Config{Root: root, Reporter: health.Console(console)})
	if err != nil {
		logf("cannot start the health loop: %v", err)
		return func() {}
	}
	return stop
}

// setupRosetta sets up the Rosetta share when the VM has one, and keeps a
// failure for config, so the run that asked for Rosetta is refused.
func setupRosetta(ctx context.Context, r *rosetta.Setup, logf func(string, ...any)) {
	res, err := r.Run(ctx)
	rosettaFault = err
	if err != nil {
		logf("cannot set up Rosetta: %v", err)
	} else if res.Registered {
		logf("Rosetta is registered for x86-64 binaries")
	}
}

// installRequestLink makes link, under base, a link to this binary, so the
// agent can run aviary-request. A link already right is left alone; anything
// else at link is replaced. The folder of link is root's, so the agent cannot
// change the link.
func installRequestLink(base, link string) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	path := filepath.Join(base, link)
	if got, err := os.Readlink(path); err == nil && got == self {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return err
	}
	return os.Symlink(self, path)
}

// commandArgs returns the arguments run takes: those after the program name,
// with "request" first when the program was started as aviary-request.
func commandArgs(argv []string) []string {
	if len(argv) == 0 {
		return nil
	}
	switch filepath.Base(argv[0]) {
	case requestCommand:
		return append([]string{"request"}, argv[1:]...)
	case siftCommand:
		return append([]string{"sift"}, argv[1:]...)
	}
	return argv[1:]
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	code := run(ctx, commandArgs(os.Args), os.Stdout, os.Stderr)
	stop()
	os.Exit(code)
}
