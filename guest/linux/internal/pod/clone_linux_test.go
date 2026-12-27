//go:build linux && podroot

package pod

import (
	"context"
	"encoding/pem"
	"net/http/cgi"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"

	"github.com/iRavenIO/aviary/go/link"
)

// The volume of a pod belongs to root, and git works in no folder of another user unless it is told to.
func TestACloneIntoAFolderOfRootInAPod(t *testing.T) {
	sh := func(text string) string {
		t.Helper()
		out, err := exec.Command("sh", "-ec", text).CombinedOutput()
		if err != nil {
			t.Fatalf("%s: %v %s", text, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	served := t.TempDir()
	sh("cd " + served + "; git init -q r; cd r; echo hello > README; git add README; " +
		"git -c user.name=a -c user.email=a@example.com commit -qm x")
	server := httptest.NewTLSServer(&cgi.Handler{
		Path: sh("git --exec-path") + "/git-http-backend",
		Env:  []string{"GIT_PROJECT_ROOT=" + served, "GIT_HTTP_EXPORT_ALL=1"},
	})
	defer server.Close()
	const authority = "/usr/local/share/ca-certificates/clone-test.crt"
	cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})
	if err := os.WriteFile(authority, cert, 0o644); err != nil { //nolint:gosec // a certificate is public
		t.Fatal(err)
	}
	sh("update-ca-certificates")
	t.Cleanup(func() { sh("rm " + authority + "; update-ca-certificates --fresh") })

	// As a volume of a pod: it belongs to root, and everybody may write. In / the root of a pod may make no folder.
	work := "/tmp/clone-test"
	sh("mkdir " + work + "; chmod 777 " + work)
	// The files belong to the program's user, and the root of a pod has no right to pass over that.
	t.Cleanup(func() {
		sh("setpriv --reuid 1000 --regid 1000 --clear-groups find " + work + " -mindepth 1 -delete; rmdir " + work)
	})
	g := NewGuest(Config{Machine: &machine{}})
	s := &session{guest: g, ctx: context.Background()}
	h, err := s.helper(link.Clone{Path: work, URL: server.URL + "/r/.git"})
	if err != nil {
		t.Fatal(err)
	}
	defer h.finish()
	m, err := link.ReadMessage(h.out, link.FilesChannel, link.GuestSide)
	if c, is := m.(link.Cloned); !is || err != nil || c.Commit != sh("git -C "+served+"/r rev-parse HEAD") {
		t.Fatalf("%+v, %v", m, err)
	}
	fi, err := os.Stat(work + "/README")
	if err != nil {
		t.Fatal(err)
	}
	if st := fi.Sys().(*syscall.Stat_t); st.Uid != 1000 {
		t.Errorf("it belongs to %d", st.Uid)
	}
}
