package together

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	aviary "github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/line"
	"github.com/iRavenIO/aviary/go/run"
)

const withALine = "line" // among the settings of a test: the *aviary.Line of the request

// lineProgram is the real av-line, with one more file that gives it descriptors.
func lineProgram(t *testing.T) string {
	t.Helper()
	at, err := buildLine()
	if err != nil {
		t.Fatal(err)
	}
	return at
}

var buildLine = sync.OnceValues(func() (string, error) {
	folder, err := build()
	if err != nil {
		return "", err
	}
	from, err := filepath.Abs("../../gateway/cmd/av-line/inherited.go")
	if err != nil {
		return "", err
	}
	with, err := filepath.Abs("testdata/line.go")
	if err != nil {
		return "", err
	}
	overlay, err := json.Marshal(map[string]any{"Replace": map[string]string{from: with}})
	if err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(folder, "line.json"), overlay, 0o600); err != nil {
		return "", err
	}
	out := filepath.Join(folder, "av-line-inherited")
	c := exec.Command("go", "build", "-overlay", filepath.Join(folder, "line.json"), "-o", out, "./cmd/av-line")
	c.Dir, c.Env = "../../gateway", append(os.Environ(), "GOWORK=off", "CGO_ENABLED=0")
	if said, err := c.CombinedOutput(); err != nil {
		return "", fmt.Errorf("av-line: %w: %s", err, said)
	}
	return out, nil
})

// The Mac of a person opens the line of a run through the core and the keeper, and av-line and the Mac find each other. Another
// key, another request and another person do not.
func TestTheMacLineOfARun(t *testing.T) {
	t.Parallel()
	own, asked, err := aviary.NewLine(line.Sign, line.Files)
	if err != nil {
		t.Fatal(err)
	}
	p, m := beginMade(t, map[string]any{withALine: asked, "run.network.mode": "allowlist", "run.network.allow": []string{listed}}, "/bin/sh", "-c", "exec sleep 600")
	look := p.core.shown(m.about)
	p.core.tell(strings.Replace(m.about, "{", `{"keeper_address":"`+m.session+`",`, 1))
	eventually(t, "a run that is running", func() bool { return look().State == run.Running })

	nothing := func(context.Context, *line.Request) error { return nil }
	answers := aviary.LineAnswers{line.Sign: nothing, line.Files: nothing}
	person := must[*aviary.Client](t)(must[aviary.Place](t)(aviary.ReadPlace(p.core.place("alice"))).Open())
	try := func(r aviary.Run, key tls.Certificate, wait time.Duration) (stood bool, err error) {
		ctx, stop := context.WithTimeout(context.Background(), wait)
		defer stop()
		err = person.Line(ctx, r, key, *asked, answers, func(up bool) {
			if up {
				stood = true
				stop()
			}
		})
		return stood, err
	}
	mine := aviary.Created(runID, string(m.run.Spec.RequestDigest))
	if stood, err := try(aviary.Created(runID, "sha384:"+strings.Repeat("0", 96)), own, time.Minute); stood || err == nil || !strings.Contains(err.Error(), "did not sign") {
		t.Errorf("the line of another request: %v, %v", stood, err)
	}
	stranger, _, err := aviary.NewLine(line.Sign)
	if err != nil {
		t.Fatal(err)
	}
	if stood, err := try(mine, stranger, 3*time.Second); stood {
		t.Errorf("the line stood for another key: %v", err)
	}
	if stood, err := try(mine, own, time.Minute); !stood {
		t.Fatalf("the line did not stand: %v", err)
	}

	// It stands until the run ends, and the log says so.
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	away := make(chan error, 1)
	up := make(chan bool, 64)
	go func() { away <- person.Line(ctx, mine, own, *asked, answers, func(now bool) { up <- now }) }()
	if !<-up {
		t.Fatal("the line began with its end")
	}
	// Less than the limit of a test, so that a record that never comes says so.
	soon, enough := context.WithTimeout(ctx, 30*time.Second)
	defer enough()
	recorded := errors.New("it is in the log")
	if err := person.Events(soon, runID, 0, func(e aviary.Event) error {
		if strings.Contains(string(e.Data), "The line to the Mac stands") {
			return recorded
		}
		return nil
	}); !errors.Is(err, recorded) {
		t.Errorf("no record says that the line stands: %v", err)
	}
	p.core.do("stop", runID)
	if <-up {
		t.Error("the line outlived the run")
	}
	stop()
	<-away
	if code := p.keeper.ends(); code != 0 {
		t.Errorf("the keeper ended with %d", code)
	}
	for _, h := range p.helpers {
		if code := h.ends(); code != 0 {
			t.Errorf("a helper ended with %d: %s", code, h.log.String())
		}
	}
}
