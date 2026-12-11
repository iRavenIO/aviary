package clean

import (
	"context"
	"testing"
)

// Negative (stage R): an image session whose agent still holds the run's
// root grant is refused by the session check.
func TestSessionCheckRefusesTheRootGrant(t *testing.T) {
	root := sessionRoot(t)
	write(t, root, RootGrantPath, RootGrantContent)
	got := check(t, root)
	if got.PrivilegeFault != RootGrantPath+" names agent" {
		t.Fatalf("fault %q", got.PrivilegeFault)
	}
}

// Clean removes the run's root grant, so the session check that follows it
// passes on an otherwise clean image.
func TestCleanRemovesTheRootGrant(t *testing.T) {
	root := sessionRoot(t)
	write(t, root, RootGrantPath, RootGrantContent)
	res, err := (&Cleaner{Root: root, Runner: &fakeRunner{}}).Clean(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	if exists(root, RootGrantPath) {
		t.Fatal("the root grant is still there")
	}
	found := false
	for _, p := range res.Removed {
		found = found || p == RootGrantPath
	}
	if !found {
		t.Errorf("removed %v", res.Removed)
	}
	if got := check(t, root); got.PrivilegeFault != "" {
		t.Fatalf("fault %q after Clean", got.PrivilegeFault)
	}
}

// Negative (stage R review, B1): a grant "once" file is removed by Clean too,
// and the session check refuses it while it is there.
func TestCleanRemovesTheOnceGrants(t *testing.T) {
	root := sessionRoot(t)
	once := RootGrantPath + "-once-3"
	write(t, root, once, AgentUser+" ALL=(root) NOPASSWD: /usr/bin/apt-get install -y jq\n")
	if got := check(t, root); got.PrivilegeFault != once+" names agent" {
		t.Fatalf("fault %q", got.PrivilegeFault)
	}
	if _, err := (&Cleaner{Root: root, Runner: &fakeRunner{}}).Clean(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	if exists(root, once) {
		t.Fatal("the grant once is still there")
	}
	if got := check(t, root); got.PrivilegeFault != "" {
		t.Fatalf("fault %q after Clean", got.PrivilegeFault)
	}
}
