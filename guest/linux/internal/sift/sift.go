// Package sift shortens the output of a command before the agent reads it. One engine runs three passes in order: the generic pass, the rule of the command (a hook
// point here; the rules come with a later stage) and the cap. Every pass is a pure function of
// its input and cannot fail the call: a panic in a pass gives that pass's input back.
//
// The engine does no I/O. The store (store.go) and `aviary-sift recall` (recall.go) keep and show
// the left-out text; the caller of the engine writes the recall line.
package sift

// Input is one command's result.
type Input struct {
	// Command is the command text as the agent wrote it.
	Command string
	Stdout  string
	Stderr  string
	// Exit is the exit code when it is known.
	Exit *int
}

// Level is how much Sift does.
type Level int

const (
	// Cap runs the generic pass and the cap.
	Cap Level = iota
	// Smart runs the generic pass, the rule of the command when one matches, and the cap.
	Smart
)

// Result is the shortened output.
type Result struct {
	Stdout string
	Stderr string
	// Rule names the rule that shortened the output; empty when none did.
	Rule     string
	BytesIn  int
	BytesOut int
	// LinesLeftOut counts the source lines the reader no longer sees.
	LinesLeftOut int
	// Lost is true when a pass or the rule left text out (not only control sequences removed):
	// the caller must keep the full text or give the input back.
	Lost bool
	// Changed is true when the output differs from the input.
	Changed bool
}

// RuleFunc is the hook point of the rules (rules.go). It gets the program and the
// arguments of the command and the output of the generic pass, and returns the shortened
// output, the rule's name and the lines it left out. ok is false when no rule applies.
type RuleFunc func(p Program, a Args, in Input, stdout, stderr string) (out, errOut, rule string, left int, ok bool)

var rules RuleFunc = builtinRules

// SetRules sets the rules of the smart level. It is meant to be called once, at start.
func SetRules(f RuleFunc) { rules = f }

// pass is one step: a pure function of its text that also says how many source lines it left
// out and whether it left any text out.
type pass func(text string) (string, int, bool)

// run runs one pass. A panic gives the pass's input back.
func run(p pass, text string) (out string, left int, lost bool) {
	defer func() {
		if recover() != nil {
			out, left, lost = text, 0, false
		}
	}()
	return p(text)
}

// Sift shortens the output of one command. A command with AVIARY_SIFT=0 in front of it, and a
// command that reads (CapOnly), get the cap only. A command that is compound, or that Parse
// cannot read, gets the generic pass and the cap; a plain `cd <folder> &&` in front does not
// count (afterCD). With Sift switched off the
// cap stays, so a very large output still cannot flood the agent's context.
func Sift(in Input, level Level) Result {
	res := Result{Stdout: in.Stdout, Stderr: in.Stderr, BytesIn: len(in.Stdout) + len(in.Stderr)}
	stdout, stderr := in.Stdout, in.Stderr
	left := 0
	both := func(p pass) {
		var a, b int
		var la, lb bool
		stdout, a, la = run(p, stdout)
		stderr, b, lb = run(p, stderr)
		left += a + b
		res.Lost = res.Lost || la || lb
	}
	matched := in
	matched.Command = afterCD(in.Command)
	program, args, ok := Parse(matched.Command)
	switch {
	case Disabled(in.Command), CapOnly(in.Command):
	default:
		both(genericLost)
		if level == Smart && ok && rules != nil {
			if o, e, rule, n, applied := runRule(program, args, matched, stdout, stderr); applied {
				res.Lost = res.Lost || o != stdout || e != stderr
				stdout, stderr, res.Rule = o, e, rule
				left += n
			}
		}
	}
	both(capLost)
	res.Stdout, res.Stderr = stdout, stderr
	res.BytesOut = len(stdout) + len(stderr)
	res.LinesLeftOut = left
	res.Changed = stdout != in.Stdout || stderr != in.Stderr
	return res
}

// runRule runs the rule hook with the same guard as a pass.
func runRule(p Program, a Args, in Input, stdout, stderr string) (out, errOut, rule string, left int, ok bool) {
	defer func() {
		if recover() != nil {
			out, errOut, rule, left, ok = stdout, stderr, "", 0, false
		}
	}()
	return rules(p, a, in, stdout, stderr)
}
