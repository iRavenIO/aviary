package run

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const rewrite = "[url \"https://github.com/\"]\n\tinsteadOf = git@github.com:\n\tinsteadOf = ssh://git@github.com/\n"

// imageGitConfig is what images built before protocol 17 carry.
const imageGitConfig = rewrite

func setHTTPS(t *testing.T, etc string, on bool) {
	t.Helper()
	if err := setGitHTTPS(etc, os.Getuid(), os.Getgid(), on); err != nil {
		t.Fatal(err)
	}
}

func gitConfigOf(t *testing.T, etc string) (string, bool) {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(etc, "gitconfig"))
	if os.IsNotExist(err) {
		return "", false
	}
	if err != nil {
		t.Fatal(err)
	}
	return string(data), true
}

// The rewrite holds only in a run without the SSH socket, at the first boot of
// a disk and again at a later one with the other setting.
func TestGitRewriteFollowsTheSocketOverTwoBoots(t *testing.T) {
	for _, first := range []bool{true, false} {
		etc := newEtc(t)
		for _, https := range []bool{first, first, !first, first} {
			setHTTPS(t, etc, https)
			got, there := gitConfigOf(t, etc)
			if https && got != rewrite {
				t.Errorf("first %v, https: %q", first, got)
			}
			if !https && there {
				t.Errorf("first %v, ssh: the file stays: %q", first, got)
			}
		}
	}
}

// An image that still has the file ends up right, and other settings stay.
func TestGitRewriteOfAnOldImage(t *testing.T) {
	const other = "[filter \"lfs\"]\n\trequired = true\n"
	for _, tc := range []struct {
		name, old  string
		https      bool
		want       string
		wantAbsent bool
	}{
		{name: "old image, ssh", old: imageGitConfig, wantAbsent: true},
		{name: "old image, https", old: imageGitConfig, https: true, want: rewrite},
		{name: "other settings, ssh", old: imageGitConfig + other, want: other},
		{name: "other settings, https", old: other + imageGitConfig, https: true, want: other + rewrite},
		{
			name: "another line in the section", want: "[url \"https://github.com/\"]\n\tpushInsteadOf = gh:\n",
			old: imageGitConfig + "\tpushInsteadOf = gh:\n",
		},
		{name: "no newline at the end", old: "[a]\n\tb = 1", https: true, want: "[a]\n\tb = 1\n" + rewrite},
	} {
		t.Run(tc.name, func(t *testing.T) {
			etc := newEtc(t)
			put(t, filepath.Join(etc, "gitconfig"), tc.old)
			setHTTPS(t, etc, tc.https)
			got, there := gitConfigOf(t, etc)
			if there == tc.wantAbsent || got != tc.want {
				t.Errorf("got %q (there %v), want %q", got, there, tc.want)
			}
		})
	}
}

// Security: a link at the path is never read or written through.
func TestGitRewriteDoesNotFollowALink(t *testing.T) {
	for _, https := range []bool{true, false} {
		etc := newEtc(t)
		victim := filepath.Join(t.TempDir(), "victim")
		put(t, victim, "[a]\n\tb = 1\n")
		at := filepath.Join(etc, "gitconfig")
		if err := os.Symlink(victim, at); err != nil {
			t.Fatal(err)
		}
		setHTTPS(t, etc, https)
		if data, err := os.ReadFile(victim); err != nil || string(data) != "[a]\n\tb = 1\n" {
			t.Errorf("victim: %q, %v", data, err)
		}
		info, err := os.Lstat(at)
		switch {
		case https && (err != nil || !info.Mode().IsRegular()):
			t.Errorf("https: %v %v", info, err)
		case https:
			if got, _ := gitConfigOf(t, etc); got != rewrite {
				t.Errorf("https: %q", got)
			}
		case !os.IsNotExist(err):
			t.Errorf("ssh: the link stays: %v", err)
		}
	}
}

func TestGitRewriteRefusesAForeignFolder(t *testing.T) {
	etc := newEtc(t)
	if err := setGitHTTPS(etc, os.Getuid()+1, os.Getgid(), true); err == nil {
		t.Error("written below a folder of another user")
	}
}

// Configure writes the rewrite for a run without the socket and takes it away
// for a run with it.
func TestConfigureSetsTheGitRewrite(t *testing.T) {
	for _, sshAgent := range []bool{false, true} {
		put(t, filepath.Join(gitRoot, "gitconfig"), imageGitConfig)
		e := newEnv(t, nil)
		m := testConfigure(e.home)
		m.MountPath, m.WorkingFolder = e.root, e.root
		m.SSHAgent = sshAgent
		if err := e.r.Configure(m); err != nil {
			t.Fatal(err)
		}
		got, there := gitConfigOf(t, gitRoot)
		if there == sshAgent || (!sshAgent && got != rewrite) {
			t.Errorf("sshAgent %v: %q %v", sshAgent, got, there)
		}
	}
}

func TestGitSignsWithTheKeyOfThePerson(t *testing.T) {
	put(t, filepath.Join(gitRoot, "gitconfig"), gitHubSection+"\n\t"+gitHubLines[0]+"\n[user]\n\tname = A")
	path := filepath.Join(t.TempDir(), "aviary", "gitconfig")
	for range 2 {
		if err := SignGitOverSSH(path); err != nil {
			t.Fatal(err)
		}
	}
	if got, err := os.ReadFile(path); err != nil || string(got) != "[user]\n\tname = A\n"+signSection {
		t.Errorf("the settings are %q %v", got, err)
	}
	if got, _ := gitConfigOf(t, gitRoot); !strings.Contains(got, gitHubSection) {
		t.Error("the settings of the image were changed")
	}
}
