package keeper

import (
	"context"
	"crypto/rand"
	"crypto/x509"
	"io"
	"log"
	"testing"
	"time"

	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/core/runkey"
	"github.com/iRavenIO/aviary/go/core/session"
	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

// behind is the stand-in as what stands behind the core's real server.
type behind struct{ c *standCore }

func (b behind) Hello(ctx context.Context, _ intake.Keeper, h intake.Hello) (intake.Welcome, error) {
	return b.c.Hello(ctx, h)
}
func (b behind) Take(ctx context.Context, _ intake.Keeper, all intake.Batch) (intake.Taken, error) {
	return b.c.Send(ctx, all)
}
func (b behind) PutFile(ctx context.Context, _ intake.Keeper, kind, name string, content io.Reader) (intake.File, error) {
	return b.c.PutFile(ctx, kind, name, content)
}
func (b behind) Files(ctx context.Context, _ intake.Keeper) ([]intake.File, error) {
	return b.c.Files(ctx)
}
func (behind) PutBody(context.Context, intake.Keeper, string, io.Reader) error { return io.EOF }
func (behind) OpenFile(context.Context, intake.Keeper, string, string) (intake.File, io.ReadCloser, error) {
	return intake.File{}, nil, io.EOF
}
func (behind) DropUpload(context.Context, intake.Keeper, intake.File) error { return io.EOF }
func (behind) SignKeys(context.Context, intake.Keeper, intake.KeyRequest) ([]byte, error) {
	return nil, io.EOF
}

// newProver gives a core with keys of its own, and its fingerprint.
func newProver(t *testing.T) (*session.Prover, string) {
	t.Helper()
	seed, number := make([]byte, 32), make([]byte, 48)
	_, _ = rand.Read(seed)
	_, _ = rand.Read(number[1:])
	var signers []record.Signer
	core := runkey.Identity{Sender: "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"}
	for _, k := range []struct {
		alg    string
		secret []byte
	}{{record.AlgMLDSA87, seed}, {record.AlgECDSAP384, number}} {
		s, err := record.NewSigner(k.alg, k.secret)
		if err != nil {
			t.Fatal(err)
		}
		signers, core.Keys = append(signers, s), append(core.Keys, s.Public())
	}
	prover, err := session.NewProver(core, func(s runkey.CoreStatement) ([]byte, error) { return runkey.SignCore(s, signers...) }, nil)
	if err != nil {
		t.Fatal(err)
	}
	return prover, core.Fingerprint()
}

// serveCore puts c behind the real server of the core, for the keeper with a pin. It gives the address and the
// fingerprint.
func serveCore(t *testing.T, c *standCore, pin string) (string, string) {
	t.Helper()
	prover, fingerprint := newProver(t)
	server := intake.NewServer(behind{c}, prover, func(_ context.Context, got string) (intake.Keeper, bool, error) {
		return intake.Keeper{Run: "run_01ARYZ6S410000000000000000", Number: 1}, got == pin, nil
	}, log.New(io.Discard, "", 0))
	ln := listen(t)
	go func() { _ = server.ServeTLS(ln, "", "") }()
	t.Cleanup(func() { _ = server.Close() })
	return ln.Addr().String(), fingerprint
}

// A whole run over the real wire of the core. A core with another fingerprint gets nothing.
func TestTheRealWireToTheCore(t *testing.T) {
	t.Parallel()
	for _, right := range []bool{true, false} {
		c := &standCore{}
		g := &guest{onStart: func(g *guest, _ link.Start) { g.run("hello", "", 0) }}
		b := newBench(t, request, g, func(conf *Config) {
			leaf, err := x509.ParseCertificate(conf.Identity.Certificate[0])
			if err != nil {
				t.Fatal(err)
			}
			address, fingerprint := serveCore(t, c, session.PinOf(leaf))
			if !right {
				_, fingerprint = serveCore(t, &standCore{}, "")
				conf.Limits.Prepare, conf.Limits.Start, conf.Flush = 20*time.Second, 2*time.Second, time.Second
			}
			client := intake.NewClient(address, conf.Identity, fingerprint)
			t.Cleanup(client.Close)
			conf.Core = client
		})
		b.over()
		if right {
			if err := b.k.LogFault(); b.run.State != run.Completed || err != nil || c.words() != "start targets opened system injector proxy netstack closed end" || len(c.files) != 1 {
				t.Errorf("%s %v: %s", b.run.State, err, c.words())
			}
			continue
		}
		if b.run.State != run.Failed || g.start != nil || c.hellos != 0 {
			t.Errorf("a run started with a core that nobody knows: %s", b.run.State)
		}
	}
}
