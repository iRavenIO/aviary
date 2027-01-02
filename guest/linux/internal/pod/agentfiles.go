//go:build linux

package pod

import (
	"context"
	"fmt"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
	"github.com/iRavenIO/aviary/guest/linux/internal/hook"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
	"github.com/iRavenIO/aviary/guest/linux/internal/run"
)

// putAgent writes what belongs to root for the agent of s: what the hooks must know of it, and its settings and guide.
func putAgent(s link.Start) error {
	if s.Form == "" {
		return nil
	}
	if err := agentform.Write(agentform.File, []byte(s.Form)); err != nil {
		return fmt.Errorf("the form of the agent: %w", err)
	}
	files := make([]proto.SystemFile, len(s.Files))
	for i, f := range s.Files {
		files[i] = proto.SystemFile{Path: f.Path, Mode: proto.SystemFileModeShared, Data: []byte(f.Text)}
	}
	return run.WriteSystemFiles("/etc", files)
}

// Modes implements Machine.
func (m *machine) Modes(said func(mode string)) (stop func(), err error) {
	return run.ListenModes(hook.ModeSocket, said)
}

// Signs implements Machine.
func (m *machine) Signs(logf func(format string, a ...any), ask func(ctx context.Context, message []byte) []byte) (stop func(), err error) {
	if err := run.SignGitOverSSH(link.SignGitConfig); err != nil {
		return nil, err
	}
	return run.ListenSSHAgent(link.SignSocket, programUID, logf, ask)
}
