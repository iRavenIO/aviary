package clean

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

const (
	cleanPasswd = "root:x:0:0:root:/root:/bin/bash\nagent:x:1000:1000::/home/agent:/bin/bash\n"
	cleanGroup  = "root:x:0:\nsudo:x:27:\nadmin:x:115:\nagent:x:1000:\n"
	cleanSudo   = "Defaults env_reset\nroot ALL=(ALL:ALL) ALL\n%sudo ALL=(ALL:ALL) ALL\n@includedir /etc/sudoers.d\n"
)

// sessionRoot is a guest root with clean account files and two homes.
func sessionRoot(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	write(t, root, "/etc/passwd", cleanPasswd)
	write(t, root, "/etc/group", cleanGroup)
	write(t, root, "/etc/sudoers", cleanSudo)
	write(t, root, "/etc/sudoers.d/README", "# files here are read by sudo\n")
	for _, d := range []string{"/root", "/home/agent"} {
		if err := os.MkdirAll(filepath.Join(root, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return root
}

func check(t *testing.T, root string) SessionFindings {
	t.Helper()
	got, err := (&Cleaner{Root: root}).CheckSession()
	if err != nil {
		t.Fatal(err)
	}
	return got
}

func TestSessionCheckCleanImage(t *testing.T) {
	got := check(t, sessionRoot(t))
	if len(got.FoundFiles) != 0 || got.PrivilegeFault != "" {
		t.Fatalf("got %+v", got)
	}
}

// Negative: every listed credential file is found in /root and in a home of
// /home, by path only. Each file is unreadable (mode 0), so a check that read
// the content would fail.
func TestSessionCheckFindsEveryCredentialFile(t *testing.T) {
	for _, home := range []string{"/root", "/home/agent", "/home/other"} {
		for _, name := range append(slices.Clone(credentialNames), ".ssh/id_ed25519", ".ssh/id_rsa") {
			t.Run(home+"/"+name, func(t *testing.T) {
				root := sessionRoot(t)
				p := filepath.Join(home, name)
				write(t, root, p, "secret")
				if err := os.Chmod(filepath.Join(root, p), 0); err != nil {
					t.Fatal(err)
				}
				got := check(t, root)
				if !slices.Equal(got.FoundFiles, []string{p}) {
					t.Fatalf("found %v, want %s", got.FoundFiles, p)
				}
			})
		}
	}
}

func TestSessionCheckIgnoresPublicKeysAndOtherFiles(t *testing.T) {
	root := sessionRoot(t)
	write(t, root, "/home/agent/.ssh/known_hosts", "x")
	write(t, root, "/home/agent/.ssh/authorized_keys", "x")
	write(t, root, "/home/agent/.bashrc", "x")
	write(t, root, "/home/agent/.config/gh/config.yml", "x")
	if got := check(t, root); len(got.FoundFiles) != 0 {
		t.Fatalf("found %v", got.FoundFiles)
	}
}

func TestSessionCheckFindsALinkWithoutFollowingIt(t *testing.T) {
	root := sessionRoot(t)
	if err := os.Symlink("/nowhere", filepath.Join(root, "root/.netrc")); err != nil {
		t.Fatal(err)
	}
	if got := check(t, root); !slices.Equal(got.FoundFiles, []string{"/root/.netrc"}) {
		t.Fatalf("found %v", got.FoundFiles)
	}
}

// Negative: each way the agent user can get root rights gives a fault.
func TestSessionCheckPrivilegeFaults(t *testing.T) {
	cases := map[string]struct{ file, text, want string }{
		"sudo group":       {"/etc/group", "root:x:0:\nsudo:x:27:agent\nagent:x:1000:\n", "agent is in the group sudo"},
		"admin group":      {"/etc/group", "admin:x:115:bob,agent\n", "agent is in the group admin"},
		"wheel group":      {"/etc/group", "wheel:x:10: agent\n", "agent is in the group wheel"},
		"primary group":    {"/etc/group", "sudo:x:1000:\n", "the group sudo is the primary group of agent"},
		"sudoers.d line":   {"/etc/sudoers.d/agent", "agent ALL=(ALL) NOPASSWD: ALL\n", "/etc/sudoers.d/agent names agent"},
		"sudoers line":     {"/etc/sudoers", cleanSudo + "agent ALL=(ALL) ALL\n", "/etc/sudoers names agent"},
		"sudoers group":    {"/etc/sudoers.d/x", "%agent ALL=(ALL) ALL\n", "/etc/sudoers.d/x names agent"},
		"sudoers gid":      {"/etc/sudoers.d/x", "%#1000 ALL=(ALL) ALL\n", "/etc/sudoers.d/x names agent"},
		"sudoers uid":      {"/etc/sudoers.d/x", "#1000 ALL=(ALL) ALL\n", "/etc/sudoers.d/x names agent"},
		"sudoers alias":    {"/etc/sudoers.d/x", "User_Alias A = bob, agent\nA ALL=(ALL) ALL\n", "/etc/sudoers.d/x names agent"},
		"sudoers all":      {"/etc/sudoers.d/x", "ALL ALL=(ALL) NOPASSWD: ALL\n", "/etc/sudoers.d/x names agent"},
		"second uid 0":     {"/etc/passwd", cleanPasswd + "toor:x:0:0::/root:/bin/bash\n", "the user toor has uid 0"},
		"agent with uid 0": {"/etc/passwd", "root:x:0:0::/root:/bin/sh\nagent:x:0:0::/home/agent:/bin/sh\n", "the user agent has uid 0"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			root := sessionRoot(t)
			write(t, root, c.file, c.text)
			if got := check(t, root); got.PrivilegeFault != c.want {
				t.Fatalf("fault %q, want %q", got.PrivilegeFault, c.want)
			}
		})
	}
}

func TestSessionCheckSudoersCommentsAndOtherUsers(t *testing.T) {
	root := sessionRoot(t)
	write(t, root, "/etc/sudoers.d/x", "# agent ALL=(ALL) ALL\nbob ALL=(ALL) ALL # not agent\n#includedir /etc/agent\n")
	write(t, root, "/etc/group", cleanGroup+"wheel:x:10:bob,agents\n")
	if got := check(t, root); got.PrivilegeFault != "" {
		t.Fatalf("fault %q", got.PrivilegeFault)
	}
}

// Negative: an account file the check cannot read, or a link in its place,
// fails the check instead of passing it.
func TestSessionCheckFailsOnUnreadableAccountFiles(t *testing.T) {
	root := sessionRoot(t)
	if err := os.Remove(filepath.Join(root, "etc/sudoers")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/dev/null", filepath.Join(root, "etc/sudoers")); err != nil {
		t.Fatal(err)
	}
	if _, err := (&Cleaner{Root: root}).CheckSession(); err == nil || !strings.Contains(err.Error(), "not a plain file") {
		t.Fatalf("link: %v", err)
	}
	if os.Getuid() == 0 {
		return // root reads a file of mode 0
	}
	root = sessionRoot(t)
	if err := os.Chmod(filepath.Join(root, "etc/sudoers.d/README"), 0); err != nil {
		t.Fatal(err)
	}
	if _, err := (&Cleaner{Root: root}).CheckSession(); err == nil {
		t.Fatal("an unreadable sudoers.d file passed")
	}
}

// write makes a file of the guest root, with its folders.
func write(t *testing.T, root, guestPath, text string) {
	t.Helper()
	p := filepath.Join(root, filepath.FromSlash(guestPath))
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}
