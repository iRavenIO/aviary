package modelcheck

import (
	"encoding/json"
	"strings"
	"testing"
)

// FuzzCheck feeds arbitrary bodies and credential values to the checker. It
// must not panic, must never echo the secret marker, and must allow only
// bodies that are valid JSON objects.
func FuzzCheck(f *testing.F) {
	s := loadShipped(f)
	f.Add([]byte(validMessages), placeholder)
	f.Add([]byte(validCount), "Bearer "+placeholder)
	for _, tc := range denyCases() {
		if len(tc.body) < 4096 {
			f.Add([]byte(tc.body), placeholder)
		}
	}
	f.Add([]byte(validCount), marker)
	f.Fuzz(func(t *testing.T, body []byte, key string) {
		h := map[string][]string{"X-Api-Key": {marker + key}}
		r := s.Check("anthropic-messages", h, cred, body)
		if r.Allowed || r.Reason != ReasonForeignCredential {
			t.Fatalf("foreign key passed: %+v", r)
		}
		assertNoMarker(t, r)
		for _, id := range s.IDs() {
			sameResult(t, s.Schema(id), body)
			r := s.Check(id, map[string][]string{"Authorization": {"Bearer " + placeholder}}, cred, body)
			if r.Allowed {
				if !json.Valid(body) || !strings.HasPrefix(strings.TrimLeft(string(body), " \t\r\n"), "{") {
					t.Fatalf("allowed a body that is not a JSON object: %q", body)
				}
			}
			if strings.ContainsAny(r.Message(), "\r\n") {
				t.Fatalf("line break in message: %q", r.Message())
			}
		}
	})
}
