// A cluster that this client reaches directly has no server for createRun: the client writes the Run and its RunAccess
// with the rights of the person, through go/core/front, and then speaks to the core in its session.
package client

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/go/core/front"
	"github.com/iRavenIO/aviary/go/record"
)

const (
	// accessMinutes is how long one access holds. [Client.Renew] gives the next one.
	accessMinutes = 24 * 60
	// findFor is how long the operator has to give a run its id.
	findFor = 90 * time.Second
	// knownFor is how long the core has to learn of a run that the operator took up.
	knownFor = 30 * time.Second
	// mostAPI is the longest answer of the API server that is read.
	mostAPI = 4 << 20
)

// cluster is what only a place has that is a cluster.
type cluster struct {
	front front.Front
	// public is the key of this client, as its SubjectPublicKeyInfo.
	public []byte
}

// cluster makes c able to write runs. It is for a place that has a relay: the relay is a way through the same API
// server, so one address is all that this client talks to.
func (p Place) cluster(c *Client, public []byte) error {
	if p.API == "" && p.Namespace == "" {
		return nil
	}
	if p.API == "" || p.Namespace == "" || p.Relay == "" {
		return errors.New("a place of a cluster has api, namespace and relay")
	}
	at, err := url.Parse(p.API)
	if err != nil {
		return errAPI
	}
	// kubectl proxy speaks plain HTTP on this machine, and signs in itself.
	ip, _ := netip.ParseAddr(at.Hostname())
	here := at.Scheme == "http" && ip.IsLoopback()
	if !here {
		if at, err = address(p.API); err != nil {
			return errAPI
		}
	} else if at.User != nil || at.RawQuery != "" || at.Fragment != "" {
		return errAPI
	}
	base := strings.TrimSuffix(at.String(), "/")
	if !strings.HasPrefix(p.Relay, base+"/") {
		return errors.New("the relay of a cluster is an address under its api: both are the same API server")
	}
	line, err := p.transport()
	if err != nil {
		return err
	}
	if here {
		line.Proxy = nil
	}
	api := &apiServer{base: base, token: p.token(), http: &http.Client{Transport: line,
		// The proof of who calls goes to no other address.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}
	c.cluster = &cluster{front: front.Front{API: api, Namespace: p.Namespace}, public: public}
	return nil
}

var errAPI = errors.New("the api of a cluster is an address that begins with https://, or with http:// and the loopback address of this machine")

// apiServer sends the requests of [front.Front].
type apiServer struct {
	base  string
	token func() (string, error)
	http  *http.Client
}

func (a *apiServer) Do(ctx context.Context, method, path string, body []byte) (int, []byte, error) {
	var from io.Reader
	if body != nil {
		from = bytes.NewReader(body)
	}
	r, err := http.NewRequestWithContext(ctx, method, a.base+path, from)
	if err != nil {
		return 0, nil, err
	}
	if method == http.MethodPatch {
		r.Header.Set("Content-Type", "application/merge-patch+json")
	} else if body != nil {
		r.Header.Set("Content-Type", "application/json")
	}
	if a.token != nil {
		token, err := a.token()
		if err != nil {
			return 0, nil, err
		}
		r.Header.Set("Authorization", "Bearer "+token)
	}
	w, err := a.http.Do(r)
	if err != nil {
		return 0, nil, err
	}
	defer func() { _ = w.Body.Close() }()
	// One byte more than is read, so that a longer answer is seen as one.
	answer, err := io.ReadAll(io.LimitReader(w.Body, mostAPI+1))
	return w.StatusCode, answer, err
}

// createOnCluster writes the Run, lets this client's key use it, and waits for the id that the operator gives it. A
// repeat with the same key and body finds the first run and gives a new access.
func (c *Client) createOnCluster(ctx context.Context, key string, body []byte) (Run, error) {
	made, err := c.cluster.front.Create(ctx, key, body)
	if err != nil {
		return Run{}, err
	}
	// The name that a secret is held against is the one that the cluster itself gave. Another one in the file of the
	// place means that the file is wrong, or that this is another person.
	if c.caller != "" && c.caller != made.Creator {
		return Run{}, errors.New("the cluster knows you by another name than created_by of the place")
	}
	c.caller = made.Creator
	if err := c.cluster.front.Access(ctx, made, c.cluster.public, accessMinutes); err != nil {
		return Run{}, err
	}
	wait, cancel := context.WithTimeout(ctx, findFor)
	defer cancel()
	for pause := max(c.pause, 100*time.Millisecond); ; pause = min(2*pause, 2*time.Second) {
		id, state, err := c.cluster.front.Find(wait, made)
		if err != nil {
			return Run{}, err
		}
		if id != "" {
			if !record.IsRunID(id) {
				return Run{}, errors.New("the place gave no id of a run")
			}
			run := Run{ID: id, State: string(state), asked: made.Request}
			run.Raw, err = json.Marshal(map[string]string{"id": id, "state": string(state)})
			c.known(ctx, id)
			return run, err
		}
		select {
		case <-wait.Done():
			return Run{}, &Error{Code: "unavailable", Message: "The run was written, and the operator of the cluster has not taken it up. A repeat with the same key finds it."}
		case <-time.After(pause):
		}
	}
}

// known waits until the core knows a new run and this client's access to it. The core learns of both a few seconds after the
// operator does, and until then it says that there is no such run. The run is there whatever comes of this, so it gives no error.
func (c *Client) known(ctx context.Context, id string) {
	wait, cancel := context.WithTimeout(ctx, knownFor)
	defer cancel()
	for pause := max(c.pause, 100*time.Millisecond); ; pause = min(2*pause, 2*time.Second) {
		_, err := c.Get(wait, id)
		var e *Error
		if !errors.As(err, &e) || e.Code != "run_not_found" {
			return
		}
		select {
		case <-wait.Done():
			return
		case <-time.After(pause):
		}
	}
}

// Renew lets this client's key use a run of a cluster for another day. A person whose right was removed cannot.
func (c *Client) Renew(ctx context.Context, id string) error {
	if !record.IsRunID(id) {
		return errRun
	}
	if c.cluster == nil {
		return errors.New("only a run of a cluster has an access that is renewed")
	}
	made, _, err := c.cluster.front.ByID(ctx, id)
	if err != nil {
		return err
	}
	return c.cluster.front.Access(ctx, made, c.cluster.public, accessMinutes)
}

// withdraw takes back a run that has not begun, on the cluster itself: it has no keeper that could stop it. done is
// false when the run has begun, or the person may not find it there: then its keeper is asked.
func (c *Client) withdraw(ctx context.Context, id string) (run Run, done bool, err error) {
	made, state, err := c.cluster.front.ByID(ctx, id)
	if err != nil {
		return Run{}, false, nil
	}
	if err := c.cluster.front.Withdraw(ctx, made); err != nil {
		if front.Begun(err) {
			return Run{}, false, nil
		}
		return Run{}, true, err
	}
	run = Run{ID: id, State: string(state)}
	run.Raw, err = json.Marshal(map[string]string{"id": id, "state": string(state)})
	return run, true, err
}

var errNoCluster = errors.New("only a place of a cluster keeps secrets: its file names api and namespace")

// SetSecret stores a key for requests to one host, in a Secret of the place's namespace. It writes over nothing. The
// caller wipes value. See [front.Front.SetSecret].
func (c *Client) SetSecret(ctx context.Context, name, host string, value []byte) error {
	if c.cluster == nil {
		return errNoCluster
	}
	return c.cluster.front.SetSecret(ctx, name, host, value)
}

// ReplaceSecret gives a Secret that SetSecret made another value. host is empty, or the one that it has.
func (c *Client) ReplaceSecret(ctx context.Context, name, host string, value []byte) error {
	if c.cluster == nil {
		return errNoCluster
	}
	return c.cluster.front.ReplaceSecret(ctx, name, host, value)
}

// RemoveSecret deletes a Secret that SetSecret made.
func (c *Client) RemoveSecret(ctx context.Context, name string) error {
	if c.cluster == nil {
		return errNoCluster
	}
	return c.cluster.front.RemoveSecret(ctx, name)
}
