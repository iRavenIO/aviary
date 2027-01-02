package live

import (
	"errors"
	"os"
	"syscall"
)

// ErrBusy says that another live copy has the folder.
var ErrBusy = errors.New("live: another live copy uses this folder")

// Local are names that each side keeps for itself unless the person says otherwise: what a build makes, which is large and fits only the
// system it was made on. They are run.filesystem.vmLocal of the built-in values.
var Local = []string{"node_modules", ".venv", "venv", "target", ".gradle", "DerivedData", "__pycache__", ".pytest_cache"}

// hold locks a folder until the file is closed or this process ends. It leaves nothing in the folder.
func hold(dir string) (*os.File, error) {
	f, err := os.Open(dir) //nolint:gosec // the caller names it
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		_ = f.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, ErrBusy
		}
		return nil, err
	}
	return f, nil
}
