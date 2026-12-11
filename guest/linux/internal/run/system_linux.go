//go:build linux

package run

import (
	"gitlab.com/koushamad/aviary/guest/linux/internal/clean"
	"gitlab.com/koushamad/aviary/guest/linux/internal/hook"
)

// NewSystem returns the Config of a real run VM: the Linux mount calls, the
// pty device and the user switch.
func NewSystem(log func(format string, args ...any)) Config {
	return Config{
		Host: osHost{}, Terminals: ptys{}, Log: log, ModeSocket: hook.ModeSocket, AccessSocket: hook.AccessSocket,
		RootGrantPath: clean.RootGrantPath, RootGrantCheck: VisudoCheck,
	}
}
