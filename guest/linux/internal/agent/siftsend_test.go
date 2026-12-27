package agent

import (
	"testing"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// Reports are never kept, so a flood of them while the channel is
// down cannot push a real answer out of the kept answers.
func TestSiftReportsNeverPushOutAnswers(t *testing.T) {
	a := &Agent{}
	a.reply(proto.StepResult{Index: 1, ExitCode: 0, DurationMs: 5, LastEventSequence: 0})
	for range 4 * HeldLimit {
		if a.sendSift(proto.SiftReport{Rule: "ls", Calls: 1, BytesIn: 1}) {
			t.Fatal("a report was taken with no control connection")
		}
	}
	if len(a.answers) != 1 || a.answers[0].kind != "stepResult" || a.answerCount != 1 {
		t.Fatalf("kept %d answers, count %d", len(a.answers), a.answerCount)
	}
	// A busy channel (another write holds it) does not block the report.
	a.replyMu.Lock()
	ok := a.sendSift(proto.SiftReport{Rule: "ls", Calls: 1, BytesIn: 1})
	a.replyMu.Unlock()
	if ok {
		t.Fatal("a report was taken while the channel was busy")
	}
}
