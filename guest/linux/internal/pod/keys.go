package pod

import (
	"crypto/tls"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/iRavenIO/aviary/go/link"
)

// The files of LinkFolder.
const (
	certFile    = "tls.crt"        // the guest's certificate, PEM
	keyFile     = "tls.key"        // its key, PEM
	pinFile     = "keeper-pin"     // the keeper's link.Pin, 96 hex digits
	addressFile = "keeper-address" // ip:port. Not a name: the pod has no resolver
)

// Way is how the guest reaches its keeper.
type Way struct {
	Config link.Config
	Keeper netip.AddrPort
}

// LoadLink reads the folder. It refuses a file that anybody but its owner, this process, may read: the
// program of the run would find the key there.
func LoadLink(folder string) (Way, error) {
	var w Way
	cert, err := readPrivate(folder, certFile)
	if err != nil {
		return w, err
	}
	key, err := readPrivate(folder, keyFile)
	if err != nil {
		return w, err
	}
	pin, err := readPrivate(folder, pinFile)
	if err != nil {
		return w, err
	}
	address, err := readPrivate(folder, addressFile)
	if err != nil {
		return w, err
	}
	// No error of these two is passed on, since it could quote the key.
	if w.Config.Identity, err = tls.X509KeyPair(cert, key); err != nil {
		return w, errors.New("the key of the link and its certificate cannot be used")
	}
	raw, err := hex.DecodeString(strings.TrimSpace(string(pin)))
	if err != nil || len(raw) != len(w.Config.Peer) {
		return w, errors.New("the pin of the keeper cannot be read")
	}
	copy(w.Config.Peer[:], raw)
	w.Keeper, err = netip.ParseAddrPort(strings.TrimSpace(string(address)))
	if err != nil || w.Keeper.Port() == 0 || w.Keeper.Addr().Zone() != "" || w.Keeper.Addr().IsUnspecified() {
		return w, errors.New("the address of the keeper is not ip:port")
	}
	w.Keeper = netip.AddrPortFrom(w.Keeper.Addr().Unmap(), w.Keeper.Port())
	return w, nil
}

func readPrivate(folder, name string) ([]byte, error) {
	f, err := os.Open(filepath.Join(folder, name))
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	if !ok || !fi.Mode().IsRegular() || st.Uid != uint32(os.Geteuid()) || fi.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("%s: only the guest program may be able to read it", f.Name())
	}
	return io.ReadAll(io.LimitReader(f, 64<<10))
}
