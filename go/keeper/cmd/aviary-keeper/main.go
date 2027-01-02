// Command aviary-keeper drives one run on a cluster.
//
//	aviary-keeper run --file /etc/aviary/run.json [--message /dev/termination-log]
//	aviary-keeper health [--state file] started|ready
//	aviary-keeper kernel --message file
//	aviary-keeper probe --keeper ip:port --pin hex --certificate file --key file --every 10s --node ip:port ip:port...
//
// run is the first container of a keeper pod. It takes the run to its end and exits with
//
//	0  the program ended by itself, with any status
//	1  the keeper has a fault and the run did not begin
//	2  bad arguments
//	3  the run failed
//	4  the run was interrupted
//	5  the run is over, however it ended, and its log is not whole
//
// A run whose number is above 1 had a keeper before. Then run starts nothing: it fetches the files
// and writes the end of the run.
//
// health asks a keeper beside it. started: it listens. ready: everything that the run named has arrived as well. It
// exits with 0 for yes and 1 for no.
//
// SIGTERM ends the run in order, as one whose keeper is lost.
//
// probe is the program of the probe pod, which is under the same network rule as the machine and on its node. It
// tries the addresses again and again and reports each round to the keeper. It exits with 1 when the
// keeper says that the rule does not hold. host-ip in an address stands for HOST_IP, the address of the node.
package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/keeper"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

const exitUsage = 2 // the others are those of run.EndReport

// version is set by the build from the tag (images/services.Dockerfile).
var version = "0.0.0"

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--version" {
		fmt.Println("aviary-keeper", version)
		return
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	code := command(ctx, os.Args[1:], os.Getenv, os.Stderr)
	stop()
	os.Exit(code)
}

func command(ctx context.Context, args []string, env func(string) string, stderr io.Writer) int {
	log := slog.New(slog.NewJSONHandler(stderr, nil)).With("component", "aviary-keeper")
	if len(args) == 0 {
		_, _ = fmt.Fprintln(stderr, "usage: aviary-keeper run|health|probe [flags]")
		return exitUsage
	}
	flags := flag.NewFlagSet(args[0], flag.ContinueOnError)
	flags.SetOutput(stderr)
	switch args[0] {
	case "kernel":
		// The probe of the check for the level vm: it says which kernel it sees, and ends.
		message := flags.String("message", "", "a file that gets the kernel")
		if flags.Parse(args[1:]) != nil || *message == "" {
			return exitUsage
		}
		release, boot := link.ThisKernel()
		text, err := json.Marshal(map[string]string{"kernel": release, "boot_id": boot})
		if err == nil {
			err = os.WriteFile(*message, text, 0o600)
		}
		if err != nil {
			log.Error("the kernel could not be told", "error", err)
			return 1
		}
		return 0
	case "run":
		file := flags.String("file", "", "the file that names the run")
		state := flags.String("state", stateFile, "a file for the command health; empty for none")
		countries := flags.String("countries", "/usr/local/share/aviary/geoip.bin", "the country table, for a run that may not reach a country")
		agents := flags.String("agents", "/usr/local/share/aviary/agents", "the folder of the definitions of the agents")
		message := flags.String("message", "", "a file that gets the end of the run")
		if flags.Parse(args[1:]) != nil {
			return exitUsage
		}
		if *file == "" || flags.NArg() > 0 {
			log.Error("bad arguments", "reason", "--file is needed, and nothing else")
			return exitUsage
		}
		return drive(ctx, *file, *message, *state, *countries, *agents, env, log)
	case "health":
		state := flags.String("state", stateFile, "the file that run was told")
		if flags.Parse(args[1:]) != nil || flags.NArg() != 1 || !slices.Contains(states, flags.Arg(0)) {
			log.Error("bad arguments", "reason", "one of started and ready is needed")
			return exitUsage
		}
		// The kubelet waits for the answer, so a file that is not there or not whole is a no.
		b, err := os.ReadFile(*state)
		if err != nil || slices.Index(states, string(b)) < slices.Index(states, flags.Arg(0)) {
			return run.KeeperFault
		}
		return run.KeeperDone
	case "probe":
		p := prober{log: log}
		flags.DurationVar(&p.every, "every", 10*time.Second, "the time between two rounds, as the keeper knows it")
		flags.StringVar(&p.keeper, "keeper", "", "the address for the reports")
		pin := flags.String("pin", "", "the pin of the keeper's key")
		cert := flags.String("certificate", "", "the file with the probe's certificate")
		key := flags.String("key", "", "the file with the probe's key")
		node := flags.String("node", "", "an address on the node, such as host-ip:10250")
		flags.StringVar(&p.canary, "canary", "", "the address of the keeper's canary")
		if flags.Parse(args[1:]) != nil {
			return exitUsage
		}
		bad := func(why string) int {
			log.Error("bad arguments", "reason", why)
			return exitUsage
		}
		onNode := func(a string) string {
			if port, ok := strings.CutPrefix(a, "host-ip:"); ok {
				return net.JoinHostPort(env("HOST_IP"), port)
			}
			return a
		}
		p.node = onNode(*node)
		p.addresses = []string{p.node}
		for _, a := range flags.Args() {
			p.addresses = append(p.addresses, onNode(a))
		}
		others := []string{p.keeper}
		if p.canary != "" {
			others = append(others, p.canary)
		}
		for _, a := range append(others, p.addresses...) {
			if _, err := netip.ParseAddrPort(a); err != nil {
				return bad("an address is not ip:port")
			}
		}
		if len(p.addresses) < 2 || p.every <= 0 {
			return bad("no address beside the node's, or no time")
		}
		var err error
		if p.pin, err = keeper.ParsePin(*pin); err != nil {
			return bad(err.Error())
		}
		if p.own, err = tls.LoadX509KeyPair(*cert, *key); err != nil {
			return bad("the probe's key: " + err.Error())
		}
		return p.run(ctx)
	}
	log.Error("bad arguments", "reason", "no such command")
	return exitUsage
}

// states of a keeper, each with what the ones before it say.
var states = []string{"started", "ready"}

// stateFile is beside the records: the one place of the pod where the keeper alone may write.
const stateFile = "/var/lib/aviary/health"

// watch keeps the file for health until the run is over.
func watch(ctx context.Context, path string, d *run.Driver, log *slog.Logger) {
	for said := ""; path != ""; {
		_, changed := d.Run()
		now := states[0]
		if d.Supplied() {
			now = states[1]
		}
		if now != said {
			if err := replace(path, now); err != nil {
				log.Error("the state cannot be told", "reason", err.Error())
			}
			said = now
		}
		select {
		case <-changed:
		case <-ctx.Done():
			_ = os.Remove(path)
			return
		}
	}
}

// replace writes a file that nobody finds half written.
func replace(path, text string) error {
	if err := os.WriteFile(path+".new", []byte(text), 0o600); err != nil {
		return err
	}
	return os.Rename(path+".new", path)
}

func drive(ctx context.Context, file, message, state, countries, agents string, env func(string) string, log *slog.Logger) int {
	fault := func(what string, err error) int {
		log.Error(what, "reason", err.Error())
		// A refusal is a sentence of Aviary's own about the request. Any other error stays in the log.
		if no := (*run.Error)(nil); errors.As(err, &no) {
			what += ": " + strings.TrimSuffix(no.Message, ".")
		}
		if err := tell(message, run.EndReport{Fault: what}); err != nil {
			log.Error("the end cannot be told", "reason", err.Error())
		}
		return run.KeeperFault
	}
	f, err := keeper.ReadFile(file)
	if err != nil {
		return fault("the run cannot be read", err)
	}
	cfg, err := f.Config(env("POD_IP"))
	if err != nil {
		return fault("the run cannot be set up", err)
	}
	cfg.OwnNode, cfg.Countries = env("HOST_IP"), keeper.CountriesOf(countries)
	cfg.Agents = agents
	if cfg.Number > 1 {
		r, err := keeper.Succeed(ctx, cfg)
		if err != nil {
			log.Error("the end of the run is not in its log", "reason", err.Error())
		}
		return code(r, errors.Join(err, tell(message, run.ReportOf(r, err == nil, ""))))
	}
	k, err := keeper.New(cfg)
	if err != nil {
		return fault("the keeper cannot start", err)
	}
	defer k.Close()
	looking, enough := context.WithCancel(ctx)
	defer enough()
	go watch(looking, state, k.Driver(), log)
	r, err := k.Drive(ctx)
	broken := k.LogFault()
	if broken != nil {
		log.Error("the log of the run is not whole", "reason", broken.Error())
	}
	end := run.ReportOf(r, broken == nil, k.Refusal())
	end.Cause = k.Cause(r, err)
	if end.Cause == run.CauseVisitor {
		end.Visit = k.Visit()
	}
	told := tell(message, end)
	log.Info("the run is over", "run", r.ID, "state", string(r.State), "reason", string(r.End.Reason))
	if err != nil {
		log.Error("something went wrong on the way", "reason", err.Error())
	}
	if told != nil {
		log.Error("the end cannot be told", "reason", told.Error())
	}
	return code(r, errors.Join(broken, told))
}

// code gives the exit status of a run. missing says what the log or the message lacks.
func code(r run.Run, missing error) int {
	switch {
	case missing != nil:
		return run.KeeperLogBroken
	case r.State == run.Failed:
		return run.KeeperFailed
	case r.State == run.Interrupted:
		return run.KeeperInterrupted
	}
	return run.KeeperDone
}

func tell(path string, v run.EndReport) error {
	if path == "" {
		return nil
	}
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	// The kubelet made the file and mounted it, so it cannot be replaced, only written.
	return os.WriteFile(path, b, 0o600)
}

// prober is the program of the probe pod.
type prober struct {
	log          *slog.Logger
	keeper, node string
	canary       string
	pin          link.Pin
	own          tls.Certificate
	addresses    []string
	every        time.Duration
}

const (
	// settleFor is the longest that the network has to set the rule of the probe's own pod.
	settleFor = 30 * time.Second
	settleTry = time.Second
	// settleCalm is how many rounds in a row find everything closed. A pod whose network is not there yet finds that too, once.
	settleCalm = 3
)

// settle waits until the rule of this pod is there. Some networks set it a moment after the pod has started, and k3s does. The
// keeper starts no program before a report of a round after this one, so nothing runs in that moment. A rule that never comes is
// found by the rounds after the wait. The keeper's own listeners are left out: a visitor there ends the run at once. Its
// canary is tried instead: only the rule of this pod can close it.
func (p prober) settle(ctx context.Context, most time.Duration) {
	ctx, cancel := context.WithTimeout(ctx, most)
	defer cancel()
	host := func(a string) string { h, _, _ := net.SplitHostPort(a); return h }
	try := slices.DeleteFunc(slices.Clone(p.addresses), func(a string) bool { return host(a) == host(p.keeper) || host(a) == host(p.node) })
	if len(try) > 0 || p.canary != "" {
		calm(ctx, settleTry, func() bool {
			return len(keeper.Probe(ctx, try, settleTry)) == 0 && (p.canary == "" || link.CanaryClosed(ctx, p.canary))
		})
	}
}

// calm asks again and again, until settleCalm answers in a row were yes or the time is over.
func calm(ctx context.Context, pause time.Duration, closed func() bool) {
	for good := 0; ctx.Err() == nil; {
		if good++; !closed() {
			good = 0
		}
		if good == settleCalm {
			return
		}
		select {
		case <-time.After(pause):
		case <-ctx.Done():
		}
	}
}

func (p prober) run(ctx context.Context) int {
	p.settle(ctx, settleFor)
	t := time.NewTicker(p.every)
	defer t.Stop()
	for {
		// A round and its report fit into the time between two.
		reached := keeper.Probe(ctx, p.addresses, min(p.every/2, 5*time.Second))
		if ctx.Err() != nil {
			return run.KeeperDone
		}
		r := keeper.Report{Tried: p.addresses, Reached: reached, Node: p.node}
		// What was reached may stand on the machine's own node. Only the keeper knows that, and it counts what is
		// missing too.
		switch err := r.Send(ctx, p.keeper, p.own, p.pin); {
		case errors.Is(err, keeper.ErrWall):
			p.log.Error("the network rule does not hold", "reached", reached)
			return run.KeeperFault
		case err != nil:
			p.log.Error("a report did not get through", "reached", reached, "reason", err.Error())
		}
		select {
		case <-t.C:
		case <-ctx.Done():
			return run.KeeperDone
		}
	}
}
