//go:build linux

package run

import (
	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
	"github.com/iRavenIO/aviary/guest/linux/internal/clean"
	"github.com/iRavenIO/aviary/guest/linux/internal/hook"
	"github.com/iRavenIO/aviary/guest/linux/internal/siftreport"
)

// NewSystem returns the Config of a real run VM: the Linux mount calls, the
// pty device and the user switch.
func NewSystem(log func(format string, args ...any)) Config {
	return Config{
		Host: osHost{}, Terminals: ptys{}, Log: log, ModeSocket: hook.ModeSocket, AgentForm: agentform.File, SiftSocket: siftreport.Socket, AccessSocket: hook.AccessSocket, SSHAgentSocket: SSHAgentSocket,
		RootGrantPath: clean.RootGrantPath, RootGrantCheck: VisudoCheck,
	}
}
