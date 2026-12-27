//go:build podroot

package pod

import (
	"io"
	"os"
	"os/exec"
	"syscall"
	"testing"
)

// A file that the program of the run could have made says nothing. Only root can test it: it needs a second user.
func TestAHintThatBelongsToTheProgram(t *testing.T) {
	const folder = "/tmp/hint-test" // where the program may write too
	if err := os.Mkdir(folder, 0o700); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.RemoveAll(folder) }()
	if err := writeHint(folder, phaseReady); err != nil {
		t.Fatal(err)
	}
	if got := Probe(folder, "ready", io.Discard); got != 0 {
		t.Fatalf("the guest's own: %d", got)
	}
	if err := os.Chmod(folder, 0o777); err != nil { //nolint:gosec // the point
		t.Fatal(err)
	}
	const path = folder + "/" + hintFile
	c := exec.Command("/bin/sh", "-c", "umask 077; mv "+path+" "+path+".old; printf '"+phaseReady.line()+"' >"+path)
	c.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: programUID, Gid: programGID}}
	if out, err := c.CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	if got := Probe(folder, "ready", io.Discard); got != 1 {
		t.Errorf("a file of the program: %d", got)
	}
}
