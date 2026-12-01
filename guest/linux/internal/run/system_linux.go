//go:build linux

package run

// NewSystem returns the Config of a real run VM: the Linux mount calls, the
// pty device and the user switch.
func NewSystem(log func(format string, args ...any)) Config {
	return Config{Host: osHost{}, Terminals: ptys{}, Log: log}
}
