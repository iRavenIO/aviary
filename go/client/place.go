package client

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/record"
)

// Place is what a person wrote down about a place before the first run. Whoever can change the file decides whom this
// client trusts.
type Place struct {
	// Server is the address of the run API, with https and without the version. With KeyFile it is a core itself.
	Server string `json:"server,omitempty"`
	// KeyFile is this client's own key, from [NewKeyFile]. With it the client has a session with a core, which knows it
	// by a RunAccess with that key and proves itself with the seal keys of Fingerprint.
	KeyFile string `json:"key_file,omitempty"`
	// Relay stands in place of Server when the core is not reached directly: the address of the service relay:session
	// behind the proxy of the Kubernetes API. CAFile and TokenFile are then those of the Kubernetes API.
	Relay string `json:"relay,omitempty"`
	// CAFile has the certificates that may vouch for the server. Without it, those of the system.
	CAFile string `json:"ca_file,omitempty"`
	// TokenFile has the proof of who calls. It is sent to this server only.
	TokenFile string `json:"token_file,omitempty"`
	// Fingerprint stands for the seal keys of the core: status.coreFingerprint of the ClusterPolicy.
	Fingerprint string `json:"fingerprint,omitempty"`
	// IdentityFile is what the core shows of itself (aviary-core-identity/v1). It has to have the fingerprint.
	IdentityFile string `json:"identity_file,omitempty"`
	// CreatedBy is the name under which the place knows the caller, such as system:serviceaccount:ci:build. The core
	// signs it with the keys of a run, and no secret goes to a run that somebody else created. Ask the cluster itself
	// for it (kubectl auth whoami), never the server of this file.
	CreatedBy string `json:"created_by,omitempty"`
	// API and Namespace make a place a cluster that is reached directly: the address of its API server, under which Relay
	// lies, and the namespace in which your runs are written. TokenFile and CAFile are those of that API server.
	API       string `json:"api,omitempty"`
	Namespace string `json:"namespace,omitempty"`

	from func(name string) ([]byte, error)
}

// small reads one of the files that the place names.
func (p Place) small(name string) ([]byte, error) {
	if p.from == nil {
		return readSmall(name)
	}
	text, err := p.from(name)
	if err == nil && len(text) > maxFile {
		err = fmt.Errorf("%s has more than %d bytes", name, maxFile)
	}
	return text, err
}

// OpenFrom is Open for a program that has the texts and no files. from gives a new copy of a text for each name that the
// place has in KeyFile, IdentityFile, CAFile and TokenFile; that of the token is asked for with each call.
func (p Place) OpenFrom(from func(name string) ([]byte, error)) (*Client, error) {
	p.from = from
	return p.Open()
}

const maxFile = 1 << 20

// ReadPlace reads the file of a place. The paths in it are seen from its folder.
func ReadPlace(path string) (Place, error) {
	text, err := readSmall(path)
	if err != nil {
		return Place{}, err
	}
	var p Place
	in := json.NewDecoder(strings.NewReader(string(text)))
	in.DisallowUnknownFields()
	if err := in.Decode(&p); err != nil {
		return Place{}, fmt.Errorf("the file of the place: %w", err)
	}
	if _, err := in.Token(); !errors.Is(err, io.EOF) {
		return Place{}, errors.New("the file of the place has more than one object")
	}
	for _, name := range []*string{&p.CAFile, &p.TokenFile, &p.IdentityFile, &p.KeyFile} {
		if *name != "" && !filepath.IsAbs(*name) {
			*name = filepath.Join(filepath.Dir(path), *name)
		}
	}
	return p, nil
}

func readSmall(path string) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	text, err := io.ReadAll(io.LimitReader(f, maxFile+1))
	if err == nil && len(text) > maxFile {
		err = fmt.Errorf("%s has more than %d bytes", path, maxFile)
	}
	return text, err
}

// address reads an address that begins with https and has no more than a host and a path.
func address(text string) (*url.URL, error) {
	at, err := url.Parse(text)
	if err != nil || at.Scheme != "https" || at.Host == "" || at.User != nil || at.RawQuery != "" || at.Fragment != "" {
		return nil, errors.New("the server of the place is an address that begins with https://")
	}
	return at, nil
}

// transport is for a server that a certificate vouches for.
func (p Place) transport() (*http.Transport, error) {
	conf := &tls.Config{MinVersion: tls.VersionTLS13}
	if p.CAFile != "" {
		text, err := p.small(p.CAFile)
		if err != nil {
			return nil, err
		}
		if conf.RootCAs = x509.NewCertPool(); !conf.RootCAs.AppendCertsFromPEM(text) {
			return nil, errors.New("ca_file has no certificate")
		}
	}
	return &http.Transport{TLSClientConfig: conf, Proxy: http.ProxyFromEnvironment, TLSHandshakeTimeout: 10 * time.Second,
		ResponseHeaderTimeout: 2 * time.Minute, IdleConnTimeout: time.Minute, DisableCompression: true,
		// The stream of a terminal needs HTTP/1.1, and one way is enough.
		TLSNextProto: map[string]func(string, *tls.Conn) http.RoundTripper{}}, nil
}

// token reads the proof of who calls each time anew, since a cluster renews the file. Nil: there is none.
func (p Place) token() func() (string, error) {
	if p.TokenFile == "" {
		return nil
	}
	return func() (string, error) {
		text, err := p.small(p.TokenFile)
		token := strings.TrimSpace(string(text))
		if err == nil && (token == "" || strings.ContainsFunc(token, func(r rune) bool { return r <= ' ' || r > '~' })) {
			err = errors.New("token_file does not hold one token")
		}
		return token, err
	}
}

// Open gives the client of a place.
func (p Place) Open() (*Client, error) {
	c := &Client{caller: p.CreatedBy, http: &http.Client{
		// The proof of who calls and a prompt go to no other address.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
	if p.KeyFile != "" {
		if err := p.session(c); err != nil {
			return nil, err
		}
	} else {
		if p.API != "" || p.Namespace != "" {
			return nil, errors.New("a place of a cluster has a key_file: its core knows a client by its key")
		}
		if _, err := address(p.Server); err != nil {
			return nil, err
		}
		if p.Relay != "" {
			return nil, errors.New("a relay leads to a core, which knows a client by its key: the place needs key_file")
		}
		line, err := p.transport()
		if err != nil {
			return nil, err
		}
		c.base, c.http.Transport, c.token = strings.TrimSuffix(p.Server, "/")+"/v1alpha1", line, p.token()
	}
	if (p.Fingerprint == "") != (p.IdentityFile == "") {
		return nil, errors.New("a place has both fingerprint and identity_file, or neither")
	}
	if p.Fingerprint != "" {
		text, err := p.small(p.IdentityFile)
		if err != nil {
			return nil, err
		}
		if c.core, err = ReadCore(text, p.Fingerprint); err != nil {
			return nil, err
		}
	}
	return c, nil
}

// Core has the seal keys of a core, after they were held against the fingerprint.
type Core struct {
	keys record.Keys
	ids  []string
}

// ReadCore reads what a core shows of itself and refuses it unless it has the fingerprint that the caller pinned.
func ReadCore(text []byte, fingerprint string) (*Core, error) {
	bad := errors.New("the identity of the core cannot be read")
	value, err := record.Parse([]byte(strings.TrimSpace(string(text))), record.MaxLine)
	if err != nil {
		return nil, bad
	}
	if schema, _ := value.Get("schema").Text(); schema != "aviary-core-identity/v1" {
		return nil, bad
	}
	names := []record.Member{record.Field("schema", record.TextValue("aviary-core-keys/v1"))}
	var keys []record.PublicKey
	core := &Core{}
	for _, item := range value.Get("keys").Items() {
		alg, _ := item.Get("alg").Text()
		raw, ok := bytesOf(item.Get("public_key"))
		key, err := record.NewPublicKey(alg, raw)
		if !ok || err != nil {
			return nil, bad
		}
		names = append(names, record.Field(alg, record.TextValue(key.ID())))
		keys, core.ids = append(keys, key), append(core.ids, key.ID())
	}
	// Both algorithms, each once: an object does not take a name twice.
	pin, err := record.ObjectValue(names...).Canonical()
	if err != nil || len(keys) != 2 {
		return nil, bad
	}
	if "sha384:"+record.DigestOf(pin).SHA384 != fingerprint {
		return nil, errors.New("the identity of the core does not have the fingerprint that was pinned")
	}
	core.keys = record.KeysOf(keys...)
	return core, nil
}
