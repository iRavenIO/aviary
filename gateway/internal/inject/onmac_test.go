package inject

import (
	"errors"
	"net"
	"net/http"
	"strings"
	"testing"

	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// TestSlotOnTheMac: a call whose value is on the Mac goes on the line, without the placeholder and without the field. Nothing is
// dialled for it, and every check of a slot holds.
func TestSlotOnTheMac(t *testing.T) {
	up, mac := &upstream{}, &upstream{}
	var gone error
	e := newEnv(t, up, envOptions{line: func() (net.Conn, error) {
		if gone != nil {
			return nil, gone
		}
		return mac.dial(t.Context(), nil, "", "the line")
	}})
	cfg := givenConfig()
	cfg.Given[0].OnMac = true
	e.send(cfg)
	e.begin(wire.ModeAllowlist)
	if got := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)); got != http.StatusOK {
		t.Fatalf("status %d", got)
	}
	if got := strings.ToLower(mac.got()); !strings.HasPrefix(got, "get /v1/models http/1.1\r\n") || !strings.Contains(got, "host: "+apiHost) ||
		strings.Contains(got, "authorization") || strings.Contains(got, strings.ToLower(PlaceholderPrefix)) || !strings.Contains(got, "accept-encoding: identity") {
		t.Errorf("the Mac got %q", got)
	}
	for name, raw := range map[string]string{
		"a foreign key":               strings.Replace(apiGet, apiPlaceholder, "another", 1),
		"the placeholder in the path": strings.Replace(apiGet, "/v1/models", "/v1/models?"+apiPlaceholder, 1),
	} {
		if got := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), raw)); got != http.StatusForbidden {
			t.Errorf("%s: status %d", name, got)
		}
	}
	gone = errors.New("closed")
	if got := status(t, e.do(header("https", apiHost, 443, ruleAPI, apiSlot), apiGet)); got != http.StatusBadGateway {
		t.Errorf("without the line: status %d", got)
	}
	if err := e.stop(); err != nil {
		t.Fatal(err)
	}
	if mac.dialCount() != 1 || up.dialCount() != 0 {
		t.Errorf("%d calls on the line, %d from here", mac.dialCount(), up.dialCount())
	}
}

func TestSlotOnTheMacNeedsTheLineAndNoValue(t *testing.T) {
	line := func() (net.Conn, error) { return nil, errors.New("not used") }
	for name, o := range map[string]envOptions{
		"no line": {}, "a value too": {line: line, given: map[string][]byte{apiSlot: []byte("value")}},
	} {
		e := newEnv(t, &upstream{}, o)
		cfg := givenConfig()
		cfg.Given[0].OnMac = true
		e.send(cfg)
		if err := e.wait(); !errors.Is(err, ErrControlFrame) {
			t.Errorf("%s: %v", name, err)
		}
	}
}
