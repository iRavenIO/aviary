// Package cluster is what a core reads and writes outside of its volume: which keeper speaks for a run, who may
// enter, since when the place is trusted, the mark, and the public ids of the seal keys.
//
// On a cluster all of it stands in the core's own namespace, and the core has no right anywhere else: the operator
// writes a ConfigMap for each run and one for the place. [Folder] is the same in files, for a test and for a machine
// without a cluster.
package cluster

import (
	"context"
	"regexp"

	"github.com/iRavenIO/aviary/go/core"
	"github.com/iRavenIO/aviary/go/record"
)

// The names of the ConfigMaps and of their members. The operator has the same.
const (
	mapPlace     = "place"
	memberSince  = "trusted_since"
	memberReader = "readers.json"
	// mapRun is followed by the uid of the Run.
	mapRun    = "run-"
	memberRun = "run.json"
	// mapCore is the one that the core writes. The chart lets it change no other.
	mapCore    = "core-keys"
	memberKeys = "keys.json"
	memberMark = "mark.json"
)

// Source is the place outside. Both forms have it.
type Source interface {
	core.Marks
	// Publish shows the ids of the seal keys to the operator, who puts them into the status of the ClusterPolicy.
	// The mark is there before.
	Publish(ctx context.Context, keys []record.PublicKey) error
	// Read gives everything as it stands now.
	Read(ctx context.Context) (Raw, error)
}

// Raw is what stands outside, before anybody has looked at it.
type Raw struct {
	// Maps are the members of each ConfigMap that is for the core.
	Maps map[string]map[string]string
	// Accesses are the objects RunAccess of the core's namespace, in JSON.
	Accesses [][]byte
}

var nameForm = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$`)

func objectName(name string) bool { return nameForm.MatchString(name) }
