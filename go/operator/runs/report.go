package runs

import (
	"errors"
	"fmt"
	"net/netip"
	"regexp"
	"slices"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/kinds/v1alpha1"
	"github.com/iRavenIO/aviary/go/run"
	corev1 "k8s.io/api/core/v1"
)

// report is the end of a run.
type report struct {
	Reason     v1alpha1.EndReason
	ExitStatus *int32
	Signal     string
	Failure    *failure
	// broken says that the log is not whole.
	broken bool
	// own says that the first keeper of the run told this end.
	own bool
	// visit is checked, and told only where the pods of the run are known: see name.
	visit *run.Visit
	// known says that the core refused the keeper as it refuses one of a run that it has seen.
	known bool
}

// Bounds of a visit that is believed.
const (
	mostVisitMS      = 24 * 60 * 60 * 1000
	mostVisitReports = 1_000_000
)

// visitOf takes a visit whose every value is in its bounds, or nothing.
func visitOf(v *run.Visit) *run.Visit {
	if v == nil {
		return nil
	}
	a, err := netip.ParseAddr(v.From)
	if err != nil || a.Zone() != "" || v.Port < 1 || v.Port > 65535 ||
		v.AfterMS < 0 || v.AfterMS > mostVisitMS || v.Reports < 0 || v.Reports > mostVisitReports {
		return nil
	}
	return &run.Visit{From: a.Unmap().String(), Port: v.Port, AfterMS: v.AfterMS, Reports: v.Reports}
}

// name adds to the message who came to the keeper, by the addresses of the pods of the run and of the nodes.
func (p *report) name(pods []corev1.Pod, nodes []corev1.Node) {
	if p.visit == nil || p.Failure == nil {
		return
	}
	when := "before the first report of the probe"
	switch n := p.visit.Reports; {
	case n == 1:
		when = "after 1 report of the probe"
	case n > 1:
		when = fmt.Sprintf("after %d reports of the probe", n)
	}
	p.Failure = &failure{p.Failure.Code, cut(fmt.Sprintf("%s %s reached port %d, %.1f s after the walls stood and %s.",
		p.Failure.Message, whoIs(netip.MustParseAddr(p.visit.From), pods, nodes), p.visit.Port,
		float64(p.visit.AfterMS)/1000, when), 1024)}
	p.visit = nil
}

func whoIs(from netip.Addr, pods []corev1.Pod, nodes []corev1.Node) string {
	is := func(text string) bool {
		a, err := netip.ParseAddr(text)
		return err == nil && a.Unmap() == from
	}
	for _, known := range []struct{ pod, name string }{
		{probePodName, "The probe"}, {agentPod, "The machine of the run"}, {keeperPodName, "The keeper itself"},
	} {
		if p := podOf(pods, known.pod); p != nil && (is(p.Status.PodIP) ||
			slices.ContainsFunc(p.Status.PodIPs, func(a corev1.PodIP) bool { return is(a.IP) })) {
			return known.name
		}
	}
	for _, n := range nodes {
		if slices.ContainsFunc(n.Status.Addresses, func(a corev1.NodeAddress) bool { return is(a.Address) }) {
			return "A node"
		}
		// What a node itself sends to a pod comes, on some networks, from the first addresses of its range for pods.
		for _, text := range append(slices.Clone(n.Spec.PodCIDRs), n.Spec.PodCIDR) {
			if r, err := netip.ParsePrefix(text); err == nil && (from == r.Masked().Addr() || from == r.Masked().Addr().Next()) {
				return "A node"
			}
		}
	}
	return fmt.Sprintf("Another address (%s)", from)
}

type failure struct{ Code, Message string }

// stateOf is the table of `EndReason` in the run API.
var stateOf = map[v1alpha1.EndReason]v1alpha1.RunState{
	v1alpha1.EndExited:      v1alpha1.StateCompleted,
	v1alpha1.EndPaused:      v1alpha1.StateCompleted,
	v1alpha1.EndStopped:     v1alpha1.StateInterrupted,
	v1alpha1.EndTimeLimit:   v1alpha1.StateInterrupted,
	v1alpha1.EndModelCalls:  v1alpha1.StateInterrupted,
	v1alpha1.EndIdle:        v1alpha1.StateInterrupted,
	v1alpha1.EndKeeperLost:  v1alpha1.StateInterrupted,
	v1alpha1.EndNotSupplied: v1alpha1.StateFailed,
	v1alpha1.EndNotStarted:  v1alpha1.StateFailed,
	v1alpha1.EndMachineLost: v1alpha1.StateFailed,
}

var (
	// aboutStart are the last words of the core for a run whose request says something about its start.
	aboutStart = map[string]failure{
		intake.CodeStartExpired: {startExpired, "The time to start this run was over. Nothing of it ran, and nothing will."},
		intake.CodeStartUnknown: {startUnknown, "The core refused to start this run. Its work may have run already."},
	}
	// knownToCore are the words with which the core refuses a keeper for a run that it has seen.
	knownToCore = []string{intake.CodeOtherSpool, intake.CodeOldKeeper, intake.CodeGone, intake.CodeRestored}

	signalForm = regexp.MustCompile(`^SIG[A-Z0-9]{1,16}$`)
	// failures has the codes that a keeper gives, and for each what a person reads. The keeper's own words are in
	// the log of the run.
	failures = map[string]string{
		"policy_refused":  "A policy does not allow this run.",
		"policy_conflict": "The policies of this run contradict each other.",
		"not_offered":     "The run asks for something that is not offered here.",
		"not_supplied":    "The files and secrets of the run did not arrive in time.",
		"start_failed":    "The program of the run could not be started.",
		"machine_lost":    "The machine was lost. Work since the last collected result is gone.",
	}
	// causes says why a program could not be started. A word that is not here is left out.
	causes = map[string]string{
		run.CauseRuleLate: "The network of the cluster did not close the way out of the machine within 30 seconds. It may not enforce network rules.",
		run.CauseVisitor:  "Somebody reached a part of the keeper that the network rule should close.",
		run.CauseWall:     "Nobody could say that the network rule holds.",
		run.CauseMachine:  "The machine did not get ready.",
		run.CauseGateway:  "A part of the keeper was lost.",
	}
)

// readMessage takes a message whole or not at all. The keeper reads bytes from the program, so its words are
// checked like those of a stranger.
func readMessage(text string, code int32) (*report, error) {
	in, err := run.ParseEndReport(text)
	if err != nil {
		return nil, err
	}
	if (code == run.KeeperFault) != (in.Fault != "") || in.Fault != "" && in != (run.EndReport{Fault: in.Fault}) {
		return nil, errors.New("a fault stands alone, with its own status")
	}
	if in.Fault != "" {
		return &report{Reason: v1alpha1.EndNotStarted, Failure: &failure{"start_failed", cut("The keeper could not begin: "+in.Fault+".", 256)}}, nil
	}
	if in.End == nil {
		return nil, errors.New("no end")
	}
	reason := v1alpha1.EndReason(in.End.Reason)
	state, ok := stateOf[reason]
	said := failures[string(in.Failure)]
	switch {
	case !ok || string(in.State) != string(state):
		return nil, fmt.Errorf("the reason %q does not go with the state %q", in.End.Reason, in.State)
	case (state == v1alpha1.StateFailed) != (in.Failure != ""):
		return nil, errors.New("a failure stands beside a failed run and nowhere else")
	case in.Failure != "" && said == "":
		return nil, errors.New("no known failure")
	case in.End.ExitStatus != nil && (*in.End.ExitStatus < 0 || *in.End.ExitStatus > 255):
		return nil, errors.New("no exit status")
	case in.End.Signal != "" && !signalForm.MatchString(in.End.Signal):
		return nil, errors.New("no signal")
	case in.Log != run.LogWhole && in.Log != run.LogBroken:
		return nil, errors.New("nothing about the log")
	}
	out := &report{Reason: reason, Signal: in.End.Signal, own: true, broken: in.Log == run.LogBroken || code == run.KeeperLogBroken}
	if n := in.End.ExitStatus; n != nil {
		out.ExitStatus = to(int32(*n)) //nolint:gosec // 0 to 255
	}
	if in.Failure != "" {
		if why := causes[in.Cause]; why != "" && in.Failure == "start_failed" {
			said += " " + why
		}
		// The core knows the id of the run from before, for example from before the Run lost its status.
		if in.Failure == "start_failed" && slices.Contains(knownToCore, in.Refusal) {
			out.known = true
			said += " The core refused to start it. If this run was known to the core from before, its work may have run already."
		}
		out.Failure = &failure{string(in.Failure), said}
		if word, ok := aboutStart[in.Refusal]; ok && in.Failure == "start_failed" {
			out.Failure = &word
		}
		if in.Failure == "start_failed" && in.Cause == run.CauseVisitor {
			out.visit = visitOf(in.Visit)
		}
	}
	return out, nil
}

// StatusOf gives the status that a run gets from a keeper pod that ended, or nothing when the keeper left no word that
// counts. Then its run is `keeper_lost`.
func StatusOf(keeper *corev1.Pod) *v1alpha1.RunStatus {
	p := reportOf(keeper)
	if p == nil {
		return nil
	}
	out := &v1alpha1.RunStatus{}
	p.write(out)
	return out
}

const (
	startExpired = "start_expired"
	startUnknown = "start_unknown"
)

// doubtful gives a run that did not start, and whose request says something about that, the word start_unknown where
// nobody can promise that it never ran. Only the core can promise it, with its own word.
func (p *report) doubtful(r *v1alpha1.Run, now time.Time) {
	before := r.Spec.StartBefore
	if p.Reason != v1alpha1.EndNotStarted || p.Failure == nil || p.Failure.Code == startExpired || p.Failure.Code == startUnknown {
		return
	}
	if p.known && (before != nil || r.Spec.StartOnce != "") || before != nil && !now.Before(before.Time) {
		p.Failure = &failure{startUnknown, cut("Its work may have run already. "+p.Failure.Message, 1024)}
	}
}

// reportOf reads the end that the keeper of a pod told. Without one the keeper died.
func reportOf(pod *corev1.Pod) *report {
	for _, c := range pod.Status.ContainerStatuses {
		if c.Name != PartKeeper || c.State.Terminated == nil {
			continue
		}
		code := c.State.Terminated.ExitCode
		switch code {
		case run.KeeperDone, run.KeeperFault, run.KeeperFailed, run.KeeperInterrupted, run.KeeperLogBroken:
		default:
			continue
		}
		out, err := readMessage(c.State.Terminated.Message, code)
		if err == nil {
			out.own = out.own && numberOf(pod) == firstKeeper
			return out
		}
		if code == run.KeeperLogBroken {
			return &report{Reason: v1alpha1.EndKeeperLost, broken: true}
		}
	}
	return nil
}

func (p *report) write(s *v1alpha1.RunStatus) {
	s.State = stateOf[p.Reason]
	s.End = &v1alpha1.RunEnd{Reason: p.Reason, ExitStatus: p.ExitStatus, Signal: p.Signal}
	if p.Failure != nil {
		s.Failure = &v1alpha1.RunFailure{Code: p.Failure.Code, Message: p.Failure.Message}
	}
}
