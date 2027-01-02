package client

import (
	"context"
	"encoding/base64"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/go/line/sign"
)

func TestWhatThisMacKnowsOfAServer(t *testing.T) {
	key, _ := sshKey(t)
	other, _ := sshKey(t)
	line := func(key []byte) string {
		return "git.example ssh-ed25519 " + base64.StdEncoding.EncodeToString(key) + "\n"
	}
	for name, one := range map[string]struct {
		lines, all string
		want       HostKnown
	}{
		"nothing":               {"", "", HostUnknown},
		"its key":               {"# Host git.example found: line 1\n" + line(key), line(key), HostSame},
		"its key beside others": {line(other) + line(key), "", HostSame},
		"another key":           {line(other), line(other), HostOther},
		"a key of another kind": {"git.example ssh-rsa " + base64.StdEncoding.EncodeToString(sshText("ssh-rsa", "x")) + "\n", "", HostUnknown},
		"a key that was lost":   {"@revoked " + line(key), "", HostOther},
		"lost for all names":    {line(key), "@revoked *" + strings.TrimPrefix(line(key), "git.example"), HostOther},
		"another name":          {"", line(other) + "|1|a|b" + strings.TrimPrefix(line(key), "git.example"), HostElsewhere},
		"a line that is out":    {"", "#" + line(key), HostUnknown},
	} {
		if got := knownIn(one.lines, one.all, key); got != one.want {
			t.Errorf("%s: %v", name, got)
		}
	}
	if KnownHost(context.Background(), "-Rgit.example", key) != HostUnknown {
		t.Error("a name became an option")
	}
}

// TestTheAgentOfOpenSSH signs with a key that ssh-keygen made, through the agent of OpenSSH.
func TestTheAgentOfOpenSSH(t *testing.T) {
	for _, program := range []string{"ssh-agent", "ssh-add", "ssh-keygen"} {
		if _, err := exec.LookPath(program); err != nil {
			t.Skip(err)
		}
	}
	dir, err := os.MkdirTemp("/tmp", "av-agent-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket, file := filepath.Join(dir, "s"), filepath.Join(dir, "key")
	agent := exec.Command("ssh-agent", "-D", "-a", socket)
	if err := agent.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = agent.Process.Kill(); _ = agent.Wait() })
	do := func(name string, args ...string) {
		t.Helper()
		c := exec.Command(name, args...)
		c.Env = append(os.Environ(), "SSH_AUTH_SOCK="+socket)
		if out, err := c.CombinedOutput(); err != nil {
			t.Fatalf("%s: %v: %s", name, err, out)
		}
	}
	do("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", file)
	do("sh", "-c", `while ! [ -S "$SSH_AUTH_SOCK" ]; do sleep 0.1; done; ssh-add -q "$0"`, file)
	text, err := os.ReadFile(file + ".pub")
	if err != nil {
		t.Fatal(err)
	}
	key, good := PublicKey(string(text))
	if !good {
		t.Fatalf("%s is no key", text)
	}
	if _, good := PublicKey("ssh-rsa " + strings.Fields(string(text))[1]); good {
		t.Error("a key with the name of another kind was taken")
	}
	p := &person{answers: []string{AnswerOnce}}
	s := p.signer(key, HostUnknown)
	s.Agent = SSHAgent(socket)
	ask := commit(key)
	if a := s.judge(context.Background(), ask); !sign.Answers(ask.Message, a.Message) {
		t.Errorf("no signature: %+v", a)
	}
}
