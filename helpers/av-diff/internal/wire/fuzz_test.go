package wire

import (
	"bytes"
	"encoding/json"
	"reflect"
	"testing"
)

// FuzzDecodeStart checks that no input panics the decoder, and that every accepted message
// passes the checks again after a round trip.
func FuzzDecodeStart(f *testing.F) {
	f.Add([]byte(goodStart))
	f.Add([]byte(`{"v":1}`))
	f.Add([]byte(`{"v":1,"exclude":[{"pattern":"[a-"}]}`))
	f.Add([]byte(`{"v":1,"aviaryFiles":["a/../b"]}`))
	f.Fuzz(func(t *testing.T, data []byte) {
		s, err := DecodeStart(bytes.NewReader(data))
		if err != nil {
			return
		}
		again, err := json.Marshal(s)
		if err != nil {
			t.Fatal(err)
		}
		s2, err := DecodeStart(bytes.NewReader(again))
		if err != nil {
			t.Fatalf("accepted message fails after a round trip: %v", err)
		}
		if !reflect.DeepEqual(normalise(s), normalise(s2)) {
			t.Fatalf("round trip changed the message: %+v vs %+v", s, s2)
		}
		for _, p := range s.AviaryFiles {
			if CheckRelPath(p, MaxPathBytes) != nil {
				t.Fatalf("accepted bad path %q", p)
			}
		}
	})
}

func normalise(s Start) Start {
	if len(s.Exclude) == 0 {
		s.Exclude = nil
	}
	if len(s.VMLocal) == 0 {
		s.VMLocal = nil
	}
	if len(s.AviaryFiles) == 0 {
		s.AviaryFiles = nil
	}
	return s
}
