package cluster

import (
	"context"
	"os"
	"path/filepath"
	"strings"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/record"
)

// Folder is the place in files, below one folder:
//
//	configmaps/<name>/<member>   as a pod sees a mounted ConfigMap
//	runaccesses/<name>.json      the object
//	mark                         the mark
//
// Whoever can write there decides who may read every run, as whoever writes in the core's namespace does.
type Folder string

func (f Folder) path(names ...string) string {
	return filepath.Join(append([]string{string(f)}, names...)...)
}

func (f Folder) marks() core.FileMarks { return core.FileMarks(f.path("mark")) }

// Load is part of [core.Marks].
func (f Folder) Load(ctx context.Context) ([]byte, error) { return f.marks().Load(ctx) }

// Save is part of [core.Marks].
func (f Folder) Save(ctx context.Context, old, next []byte) error {
	return f.marks().Save(ctx, old, next)
}

// Publish is part of [Source].
func (f Folder) Publish(_ context.Context, keys []record.PublicKey) error {
	text, err := keysText(keys)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(f.path("configmaps", mapCore), 0o700); err != nil {
		return err
	}
	return os.WriteFile(f.path("configmaps", mapCore, memberKeys), []byte(text), 0o600)
}

// Read is part of [Source].
func (f Folder) Read(context.Context) (Raw, error) {
	out := Raw{Maps: map[string]map[string]string{}}
	maps, err := os.ReadDir(f.path("configmaps"))
	if err != nil {
		return Raw{}, err
	}
	for _, m := range maps {
		if m.Name() != mapPlace && !strings.HasPrefix(m.Name(), mapRun) {
			continue
		}
		members, err := os.ReadDir(f.path("configmaps", m.Name()))
		if err != nil {
			return Raw{}, err
		}
		data := map[string]string{}
		for _, member := range members {
			text, err := os.ReadFile(f.path("configmaps", m.Name(), member.Name()))
			if err != nil {
				return Raw{}, err
			}
			data[member.Name()] = string(text)
		}
		out.Maps[m.Name()] = data
	}
	accesses, err := filepath.Glob(f.path("runaccesses", "*.json"))
	if err != nil {
		return Raw{}, err
	}
	for _, path := range accesses {
		text, err := os.ReadFile(path)
		if err != nil {
			return Raw{}, err
		}
		out.Accesses = append(out.Accesses, text)
	}
	return out, nil
}
