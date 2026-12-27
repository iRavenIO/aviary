package intake

import "github.com/iRavenIO/aviary/go/record"

// Keeper is who speaks to the core: the keeper with this number of this run. The core finds it by the key that
// the other end proved in the session, and in nothing that was sent.
type Keeper struct {
	Run    string
	Number int64
}

func (k Keeper) valid() bool { return record.IsRunID(k.Run) && k.Number >= 1 && k.Number <= maxWhole }
