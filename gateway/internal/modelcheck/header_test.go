package modelcheck

import (
	"fmt"
	"strings"
	"testing"
)

// assertNoMarker fails when the marker appears in any output of r.
func assertNoMarker(t testing.TB, r Result) {
	t.Helper()
	for _, out := range []string{r.Message(), r.Field, string(r.Reason), fmt.Sprintf("%+v", r), fmt.Sprintf("%#v", r)} {
		if strings.Contains(out, marker) || strings.Contains(out, "MARKER") {
			t.Fatalf("secret marker in output: %q", out)
		}
	}
}

func TestForeignCredential(t *testing.T) {
	s := loadShipped(t)
	cases := []struct {
		name   string
		header map[string][]string
	}{
		{"x-api-key raw", map[string][]string{"X-Api-Key": {marker}}},
		{"x-api-key lower", map[string][]string{"x-api-key": {marker}}},
		{"x-api-key odd case", map[string][]string{"X-API-KEY": {marker}}},
		{"authorization bearer", map[string][]string{"Authorization": {"Bearer " + marker}}},
		{"authorization basic", map[string][]string{"Authorization": {"Basic " + marker}}},
		{"second value foreign", map[string][]string{"X-Api-Key": {placeholder, marker}}},
		{"placeholder then secret", map[string][]string{"Authorization": {"Bearer " + placeholder + " " + marker}}},
		{"secret then placeholder", map[string][]string{"Authorization": {marker + " " + placeholder}}},
		{"comma joined", map[string][]string{"X-Api-Key": {placeholder + "," + marker}}},
		{"prefix glued to secret", map[string][]string{"X-Api-Key": {"avx_ph_" + marker + "+x"}}},
		{"prefix only", map[string][]string{"X-Api-Key": {"avx_ph_"}}},
		{"prefix case", map[string][]string{"X-Api-Key": {"AVX_PH_anthropic_0123"}}},
		{"empty value", map[string][]string{"X-Api-Key": {""}}},
		{"tab inside", map[string][]string{"Authorization": {"Bearer\t" + marker}}},
		{"two spaces", map[string][]string{"Authorization": {"Bearer  " + placeholder}}},
		{"name with space", map[string][]string{" x-api-key": {marker}}},
		{"too long", map[string][]string{"X-Api-Key": {"avx_ph_" + strings.Repeat("a", MaxPlaceholderBytes)}}},
		{"one good one bad header", map[string][]string{"X-Api-Key": {placeholder}, "Authorization": {"Bearer " + marker}}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := s.Check("anthropic-messages", tc.header, cred, []byte(validMessages))
			if r.Allowed || r.Reason != ReasonForeignCredential {
				t.Fatalf("got %+v, want foreign credential", r)
			}
			assertNoMarker(t, r)
		})
	}
}

func TestPlaceholderAccepted(t *testing.T) {
	for _, v := range []string{placeholder, "Bearer " + placeholder, "bearer " + placeholder, " " + placeholder + " "} {
		if r := CheckHeaders(map[string][]string{"Authorization": {v}}, cred); !r.Allowed {
			t.Errorf("%q denied: %+v", v, r)
		}
	}
	if r := CheckHeaders(map[string][]string{"Cookie": {marker}}, cred); !r.Allowed {
		t.Errorf("a header not listed as a credential header was checked: %+v", r)
	}
}

// TestHeaderCheckedBeforeBody: a foreign credential is reported even when
// the body is also bad, so the alert is never lost behind a schema denial.
func TestHeaderCheckedBeforeBody(t *testing.T) {
	s := loadShipped(t)
	r := s.Check("anthropic-messages", map[string][]string{"X-Api-Key": {marker}}, cred, []byte(`{"container":1}`))
	if r.Reason != ReasonForeignCredential {
		t.Fatalf("got %+v", r)
	}
	assertNoMarker(t, r)
}

func TestMisconfiguredFailsClosed(t *testing.T) {
	for _, c := range []Credentials{
		{},
		{PlaceholderPrefix: "avx_ph_"},
		{HeaderNames: []string{"x-api-key"}},
		{PlaceholderPrefix: "avx ph", HeaderNames: []string{"x-api-key"}},
	} {
		r := CheckHeaders(map[string][]string{"X-Api-Key": {marker}}, c)
		if r.Allowed || r.Reason != ReasonMisconfigured {
			t.Fatalf("%+v: got %+v", c, r)
		}
		assertNoMarker(t, r)
	}
}

// TestMarkerNeverInBodyResults: a body that carries the marker in every
// value position never echoes it; only field names from the schema or a
// path appear.
func TestMarkerNeverInBodyResults(t *testing.T) {
	s := loadShipped(t)
	bodies := []string{
		msgBody(`,"metadata":"` + marker + `","container":"` + marker + `"`),
		blockBody(`{"type":"image","source":{"type":"url","url":"` + marker + `"}}`),
		toolBody(`{"type":"web_search_20250305","name":"` + marker + `"}`),
		blockBody(`{"type":"text","text":"` + marker + `","file_id":"` + marker + `"}`),
	}
	for _, b := range bodies {
		r := s.Check("anthropic-messages", okHeader(), cred, []byte(b))
		if r.Allowed {
			t.Fatalf("allowed: %s", b)
		}
		assertNoMarker(t, r)
	}
}

// TestEncodedBodyDenied is the negative test for review finding B2-8: a
// compressed body is refused by name before its bytes are read.
func TestEncodedBodyDenied(t *testing.T) {
	s := loadShipped(t)
	for _, v := range []string{"gzip", "br", "zstd", "deflate", "identity, gzip", "", "x-gzip"} {
		for _, name := range []string{"Content-Encoding", "content-encoding", "CONTENT-ENCODING"} {
			h := okHeader()
			h[name] = []string{v}
			r := s.Check("anthropic-messages", h, cred, []byte(validMessages))
			if r.Allowed || r.Reason != ReasonEncodedBody || r.Field != "content-encoding" {
				t.Fatalf("%s: %q: %+v", name, v, r)
			}
		}
	}
	h := okHeader()
	h["Content-Encoding"] = []string{"identity", "gzip"}
	if r := s.Check("anthropic-messages", h, cred, []byte(validMessages)); r.Reason != ReasonEncodedBody {
		t.Fatalf("second value not checked: %+v", r)
	}
	for _, v := range []string{"identity", "Identity", " identity "} {
		h := okHeader()
		h["Content-Encoding"] = []string{v}
		if r := s.Check("anthropic-messages", h, cred, []byte(validMessages)); !r.Allowed {
			t.Fatalf("%q denied: %+v", v, r)
		}
	}
}
