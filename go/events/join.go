package events

import (
	"crypto/sha256"
	"crypto/sha512"
	"encoding/hex"

	"github.com/iRavenIO/aviary/go/record"
)

// Spool takes the bytes of one captured part, for example into a file. Write adds bytes. Keep is
// called once, with the two digests of a part that is whole enough to store, and Discard for a part
// that is let go. A Keep that fails makes the part a lost blob.
type Spool interface {
	Write(data []byte) (int, error)
	Keep(sha256, sha384 string) error
	Discard()
}

// The parts of an exchange, in the Mac's order, and their names in the record.
var partNames = []struct{ wire, name string }{
	{"request-headers", "requestHeaders"},
	{"request-body", "requestBody"},
	{"response-headers", "responseHeaders"},
	{"response-body", "responseBody"},
}

type capture struct {
	Exchange uint64 `json:"exchange"`
	Part     string `json:"part"`
	Seq      uint64 `json:"seq"`
	Data     []byte `json:"data"`
	Last     bool   `json:"last"`
	Cut      bool   `json:"cut"`
	Size     uint64 `json:"size"`
	SHA384   string `json:"sha384"`
}

type partState struct {
	spool          Spool
	sum256, sum384 interface {
		Write([]byte) (int, error)
		Sum([]byte) []byte
	}
	size, next             uint64
	cut, complete, dropped bool
	failed                 bool
	loss                   string
}

type joined struct {
	sha256, sha384, loss string
	cut, failed          bool
}

func (j joined) blob(name string) record.Blob {
	return record.Blob{Part: name, Name: j.sha256, SHA384: j.sha384}
}

func blobOf(name string, data []byte) record.Blob {
	a, b := sha256.Sum256(data), sha512.Sum384(data)
	return record.Blob{Part: name, Name: hex.EncodeToString(a[:]), SHA384: hex.EncodeToString(b[:])}
}

// captureJoin joins the capture chunks of exchanges until the exchange record that names them
// arrives. The bytes are inert: nothing reads them.
type captureJoin struct {
	newSpool func() Spool
	open     map[uint64]map[string]*partState
	// taken holds the exchanges already taken: late chunks are dropped without a count.
	taken map[uint64]bool
	// dropped counts the parts lost: out of order, never ended, or never come.
	dropped int
	// unstored counts the whole parts a spool could not keep.
	unstored int
}

func (j *captureJoin) add(c capture, keepBodies bool) {
	body := c.Part == "request-body" || c.Part == "response-body"
	known := c.Part == "request-headers" || c.Part == "response-headers" || body
	if !known || j.taken[c.Exchange] {
		return
	}
	parts := j.open[c.Exchange]
	if !keepBodies && body {
		if c.Seq == 0 && parts == nil {
			j.open[c.Exchange] = map[string]*partState{}
		}
		return
	}
	state := parts[c.Part]
	// A chunk of a part that never began keeps no state.
	if state == nil && c.Seq != 0 {
		j.dropped++
		return
	}
	if parts == nil {
		parts = map[string]*partState{}
		j.open[c.Exchange] = parts
	}
	if state == nil {
		state = &partState{spool: j.newSpool(), sum256: sha256.New(), sum384: sha512.New384()}
		parts[c.Part] = state
	}
	if state.dropped {
		return
	}
	// A chunk after the last one, a duplicate or a gap drops the whole part.
	if state.complete || c.Seq != state.next {
		state.spool.Discard()
		state.dropped = true
		j.dropped++
		return
	}
	if _, err := state.spool.Write(c.Data); err != nil {
		state.failed = true
	}
	state.sum256.Write(c.Data)
	state.sum384.Write(c.Data)
	state.size += uint64(len(c.Data))
	state.next++
	state.cut = state.cut || c.Cut
	if c.Last {
		state.complete = true
		if state.size != c.Size || hex.EncodeToString(state.sum384.Sum(nil)) != c.SHA384 {
			state.loss = "digest mismatch"
		} else if state.cut {
			state.loss = "the proxy did not send the whole part"
		}
	}
}

// take gives the complete parts of an exchange and lets the others go. A part whose spool failed is
// left out.
func (j *captureJoin) take(key uint64) map[string]joined {
	j.taken[key] = true
	parts, ok := j.open[key]
	if !ok {
		j.dropped++
		return nil
	}
	delete(j.open, key)
	out := map[string]joined{}
	for name, state := range parts {
		if !state.complete && !state.dropped {
			j.dropped++
		}
		if !state.complete || state.dropped {
			state.spool.Discard()
			continue
		}
		done := joined{
			sha256: hex.EncodeToString(state.sum256.Sum(nil)),
			sha384: hex.EncodeToString(state.sum384.Sum(nil)),
			loss:   state.loss, cut: state.cut,
		}
		if state.failed || state.spool.Keep(done.sha256, done.sha384) != nil {
			state.spool.Discard()
			j.unstored++
			continue
		}
		out[name] = done
	}
	return out
}

// close lets every open exchange go and counts its parts as lost.
func (j *captureJoin) close() {
	for _, parts := range j.open {
		for _, state := range parts {
			state.spool.Discard()
			if !state.dropped {
				j.dropped++
			}
		}
	}
	clear(j.open)
}
