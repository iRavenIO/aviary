package together

import (
	"os"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/run"
)

// following is a run of the operator that `aviary-run follow` shows, through the real core and the real keeper.
func following(t *testing.T, program string) (*place, *process) {
	t.Helper()
	p, m := beginMade(t, nil, "/bin/sh", "-c", program)
	look := p.core.shown(m.about) // it tells the core of the run without the address, so the address comes after it
	p.core.tell(strings.Replace(m.about, "{", `{"keeper_address":"`+m.session+`",`, 1))
	eventually(t, "a run that is running", func() bool { return look().State == run.Running })
	follow := start(t, "aviary-run follow", p.core.command("follow", runID))
	eventually(t, "the first line of the program", func() bool { return strings.Contains(follow.log.String(), "hello") })
	return p, follow
}

func TestFollowShowsARunToItsEnd(t *testing.T) {
	t.Parallel()
	enough := t.TempDir() + "/enough"
	p, follow := following(t, `echo hello; while [ ! -e `+enough+` ]; do sleep 0.1; done; echo bye; exit 3`)
	if err := os.WriteFile(enough, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	// No operator runs in this stand, so the status and the reason come from what the keeper recorded.
	status := follow.ends()
	if said := follow.log.String(); status != 3 || !strings.Contains(said, "bye") || !strings.Contains(said, "is completed") {
		t.Errorf("follow ended with %d and said: %s", status, said)
	}
	if code := p.keeper.ends(); code != 0 || !strings.Contains(read(t, p.folder+"/message"), `"exit_status":3`) {
		t.Errorf("the keeper ended with %d and said %s", code, read(t, p.folder+"/message"))
	}
}

func TestStopEndsARunThatIsFollowed(t *testing.T) {
	t.Parallel()
	p, follow := following(t, `echo hello; exec sleep 600`)
	if out, code := p.core.ask("stop", runID); code != 0 {
		t.Fatalf("stop ended with %d: %s", code, out)
	}
	// The keeper's record of a stopped program says `run-ended` without a signal, so without an operator there is no
	// status of the program to give.
	if status, said := follow.ends(), follow.log.String(); status != 70 || !strings.Contains(said, "interrupted: stopped") {
		t.Errorf("follow ended with %d and said: %s", status, said)
	}
	if code := p.keeper.ends(); code != 0 || !strings.Contains(read(t, p.folder+"/message"), `"reason":"stopped"`) {
		t.Errorf("the keeper ended with %d and said %s", code, read(t, p.folder+"/message"))
	}
}
