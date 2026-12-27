package inject

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/gateway/internal/httpcanon"
	"github.com/iRavenIO/aviary/gateway/internal/policy"
	"github.com/iRavenIO/aviary/gateway/internal/wire"
)

// cloneSlot has a point, which no slot of a rule can have.
const cloneSlot = "files.git"

// cloneLogin is the login of the run's own clone of a private repository.
// The machine does not know that there is one and sends no placeholder: the
// injector adds it to a request that a rule of the clone allows, and to
// nothing else. Those rules name one host, one port, and the two paths of a
// fetch from one repository.
type cloneLogin struct {
	rules []string
	user  string
	slot  *slot
}

func newCloneLogin(rules []string, login []byte) (*cloneLogin, error) {
	if len(rules) == 0 {
		return nil, nil
	}
	user, secret, ok := bytes.Cut(login, []byte(":"))
	if !ok || len(user) == 0 || len(secret) == 0 {
		return nil, fmt.Errorf("%w: a private clone, and no login for it", ErrControlFrame)
	}
	for _, b := range login {
		if b <= ' ' || b > '~' {
			return nil, fmt.Errorf("%w: the login of the clone holds a byte that a header cannot", ErrControlFrame)
		}
	}
	var held [16]byte
	if _, err := rand.Read(held[:]); err != nil {
		return nil, err
	}
	return &cloneLogin{rules: slices.Clone(rules), user: string(user), slot: &slot{
		name: cloneSlot, kind: wire.CredentialBasic, header: basicHeader,
		placeholder: PlaceholderPrefix + "clone_" + hex.EncodeToString(held[:]), secret: slices.Clone(secret),
	}}, nil
}

// cloneSwap gives the login for a request of the clone, or nil. The caller
// holds s.secretMu for reading.
func (s *Server) cloneSwap(st *state, req *httpcanon.Request) *swap {
	if s.clone == nil || len(s.clone.slot.secret) == 0 || req.Scheme != "https" {
		return nil
	}
	for _, f := range req.Header {
		if f.Name == basicHeader {
			return nil // the machine speaks for itself
		}
	}
	// Any rule can have allowed the request. The login goes only where a rule
	// of the clone does so by itself.
	only := st.pol
	only.Mode, only.Rules = policy.ModeAllowlist, nil
	for _, r := range st.pol.Rules {
		if st.added[r.ID] && slices.Contains(s.clone.rules, r.ID) {
			only.Rules = append(only.Rules, r)
		}
	}
	if len(only.Rules) == 0 || !policy.Decide(only, req.Policy()).Allowed || !fetches(req) {
		return nil
	}
	secret := string(s.clone.slot.secret)
	pair := s.clone.user + ":" + secret
	return &swap{
		slot: s.clone.slot, index: -1, value: "Basic " + base64.StdEncoding.EncodeToString([]byte(pair)),
		basicPlain: pair,
	}
}

// fetches says that a request belongs to a fetch and not to a push, whatever
// the rule says.
func fetches(req *httpcanon.Request) bool {
	path, query, _ := strings.Cut(req.Target, "?")
	switch req.Method {
	case "GET":
		return strings.HasSuffix(path, "/info/refs") && query == "service=git-upload-pack"
	case "POST":
		return strings.HasSuffix(path, "/git-upload-pack") && query == ""
	}
	return false
}

// forgetClone wipes the login when a rule of the clone goes, or was refused
// for the reason why. An answer that
// is on its way stays masked.
func (s *Server) forgetClone(rule, why string) {
	if s.clone == nil || !slices.Contains(s.clone.rules, rule) {
		return
	}
	s.secretMu.Lock()
	had := len(s.clone.slot.secret) > 0
	clear(s.clone.slot.secret)
	s.clone.slot.secret = nil
	clear(s.cfg.CloneLogin)
	s.secretGen.Add(1)
	s.secretMu.Unlock()
	if had {
		s.record(wire.CloneLoginGone{Refused: why}) // the program starts only when the keeper has read it
		s.log.Info("the login of the clone is gone")
	}
}
