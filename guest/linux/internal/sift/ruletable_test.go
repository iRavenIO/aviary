package sift

import "testing"

// TestRuleTable prints what every rule saves beyond the generic pass, over its fixtures
// (go test -run TestRuleTable -v). Sizes are bytes of stdout and stderr together; the last
// column does not count the recall line.
func TestRuleTable(t *testing.T) {
	set, err := builtin()
	if err != nil {
		t.Fatal(err)
	}
	t.Log("program | case | in | generic | rule | % beyond generic")
	for _, f := range fixtures(t) {
		p, a, ok := Parse(f.command)
		if !ok || set.match(p, a) == nil {
			continue
		}

		stdout, _ := generic(f.stdout)
		stderr, _ := generic(f.stderr)
		before := len(stdout) + len(stderr)
		after := before
		if out, errOut, _, _, ok := set.apply(p, a, Input{Command: f.command}, stdout, stderr); ok {
			after = len(out) + len(errOut)
		}
		t.Logf("%s | %s | %d | %d | %d | %d", f.program, f.name, len(f.stdout)+len(f.stderr), before, after,
			100*(before-after)/max(before, 1))
	}
}
