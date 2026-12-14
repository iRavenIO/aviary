package regcache

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
)

// Docker Hub defaults of the spike. The upstream is fixed; only tests change it.
const (
	DefaultUpstream = "https://" + policy.RegistryUpstreamHost
	DefaultRealm    = "https://" + policy.RegistryTokenHost + "/token"
	maxTokenBody    = 64 << 10
	maxRedirects    = 5
)

// Errors of the upstream client.
var (
	ErrRealm    = errors.New("auth realm not allowed")
	ErrRedirect = errors.New("redirect not allowed")
	ErrAuth     = errors.New("upstream auth failed")
)

// Counters counts upstream traffic for the spike's stats page.
type Counters struct {
	Requests       atomic.Int64 // every HTTP round trip to any upstream host
	TokenFetches   atomic.Int64
	TagHeads       atomic.Int64
	ManifestGets   atomic.Int64
	BlobGets       atomic.Int64
	RedirectFollow atomic.Int64
	Probes         atomic.Int64 // HEADs that confirm a repository holds cached content
}

// UpstreamConfig names the registry, the one auth realm accepted, and which
// redirect targets a blob may be fetched from.
type UpstreamConfig struct {
	Base  string // scheme://host of the registry, no trailing slash
	Realm string // the exact realm string accepted in a Bearer challenge
	// RedirectAllowed decides a redirect target. Nil means DockerRedirect.
	RedirectAllowed func(*url.URL) bool
	Transport       http.RoundTripper // nil: a transport with timeouts
}

// DockerRedirect allows an https target on port 443 whose host is one of the
// pinned blob hosts, policy.RegistryBlobHosts, exactly. The gateway opens the
// forward only when the run's policy allows each of those hosts, so the cache
// never follows a redirect to a host the run's policy does not allow (review
// of K2, B2).
func DockerRedirect(u *url.URL) bool {
	if u == nil || u.Scheme != "https" || u.User != nil || u.Port() != "" && u.Port() != "443" {
		return false
	}
	return slices.Contains(policy.RegistryBlobHosts, u.Hostname())
}

// Upstream fetches from one registry with the anonymous token flow.
type Upstream struct {
	cfg      UpstreamConfig
	client   *http.Client
	counters *Counters

	mu     sync.Mutex
	tokens map[string]token // by scope
}

type token struct {
	value   string
	expires time.Time
}

// NewUpstream returns a client for cfg. It never follows a redirect by itself.
func NewUpstream(cfg UpstreamConfig, c *Counters) *Upstream {
	if cfg.RedirectAllowed == nil {
		cfg.RedirectAllowed = DockerRedirect
	}
	tr := cfg.Transport
	if tr == nil {
		tr = &http.Transport{
			Proxy:                 nil,
			DialContext:           (&net.Dialer{Timeout: 10 * time.Second}).DialContext,
			TLSHandshakeTimeout:   10 * time.Second,
			ResponseHeaderTimeout: 30 * time.Second,
			IdleConnTimeout:       60 * time.Second,
			MaxIdleConnsPerHost:   8,
		}
	}
	return &Upstream{
		cfg:      cfg,
		counters: c,
		tokens:   map[string]token{},
		client: &http.Client{
			Transport: tr,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
	}
}

func scopeFor(repo string) string { return "repository:" + repo + ":pull" }

// Do sends one request for repo to the registry path (starting with "/v2/").
// On a 401 Bearer challenge it fetches a token from the allowed realm and
// retries once. On a redirect it follows to an allowed host without the
// Authorization header. The caller closes the body.
func (u *Upstream) Do(ctx context.Context, method, repo, path string, accept []string) (*http.Response, error) {
	resp, err := u.authed(ctx, method, repo, path, accept)
	if err != nil {
		return nil, err
	}
	return u.follow(ctx, method, resp, accept)
}

// Probe sends one HEAD for repo to the registry path and reports whether the
// registry holds it there: a 200, or a redirect with a Location, which the
// registry sends only for content it would serve. The redirect is not
// followed, so a probe never reaches another host. A 404 is false with no
// error; any other answer is an error.
func (u *Upstream) Probe(ctx context.Context, repo, path string, accept []string) (bool, error) {
	resp, err := u.authed(ctx, http.MethodHead, repo, path, accept)
	if err != nil {
		return false, err
	}
	drain(resp)
	switch {
	case resp.StatusCode == http.StatusOK:
		return true, nil
	case isRedirect(resp.StatusCode) && resp.Header.Get("Location") != "":
		return true, nil
	case resp.StatusCode == http.StatusNotFound:
		return false, nil
	}
	return false, fmt.Errorf("%w: probe status %d", errUpstream, resp.StatusCode)
}

// authed sends one request to the registry and answers a Bearer challenge
// once. It does not follow a redirect.
func (u *Upstream) authed(ctx context.Context, method, repo, path string, accept []string) (*http.Response, error) {
	scope := scopeFor(repo)
	target := u.cfg.Base + path
	resp, err := u.send(ctx, method, target, accept, u.cachedToken(scope))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode == http.StatusUnauthorized {
		ch := resp.Header.Get("WWW-Authenticate")
		drain(resp)
		tok, err := u.fetchToken(ctx, ch, scope)
		if err != nil {
			return nil, err
		}
		resp, err = u.send(ctx, method, target, accept, tok)
		if err != nil {
			return nil, err
		}
		if resp.StatusCode == http.StatusUnauthorized {
			drain(resp)
			return nil, ErrAuth
		}
	}
	return resp, nil
}

// follow walks redirects by hand. The bearer token belongs to the registry
// alone, so no hop after the first carries it.
func (u *Upstream) follow(ctx context.Context, method string, resp *http.Response, accept []string) (*http.Response, error) {
	for hops := 0; isRedirect(resp.StatusCode); hops++ {
		loc := resp.Header.Get("Location")
		base := resp.Request.URL
		drain(resp)
		if hops >= maxRedirects || loc == "" {
			return nil, ErrRedirect
		}
		next, err := base.Parse(loc)
		if err != nil || !u.cfg.RedirectAllowed(next) {
			return nil, fmt.Errorf("%w: %s", ErrRedirect, redactURL(next))
		}
		u.counters.RedirectFollow.Add(1)
		resp, err = u.send(ctx, method, next.String(), accept, "")
		if err != nil {
			return nil, err
		}
	}
	return resp, nil
}

func isRedirect(code int) bool {
	switch code {
	case http.StatusMovedPermanently, http.StatusFound, http.StatusSeeOther,
		http.StatusTemporaryRedirect, http.StatusPermanentRedirect:
		return true
	}
	return false
}

func (u *Upstream) send(ctx context.Context, method, target string, accept []string, bearer string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, method, target, nil)
	if err != nil {
		return nil, err
	}
	for _, a := range accept {
		req.Header.Add("Accept", a)
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	u.counters.Requests.Add(1)
	if c, ok := ctx.Value(reqCountKey{}).(*atomic.Int64); ok {
		c.Add(1)
	}
	return u.client.Do(req)
}

func (u *Upstream) cachedToken(scope string) string {
	u.mu.Lock()
	defer u.mu.Unlock()
	t, ok := u.tokens[scope]
	if !ok || time.Now().After(t.expires) {
		return ""
	}
	return t.value
}

// fetchToken answers a Bearer challenge. The realm must equal the configured
// realm exactly, so a hostile registry cannot send the cache elsewhere.
func (u *Upstream) fetchToken(ctx context.Context, challenge, scope string) (string, error) {
	scheme, params := ParseChallenge(challenge)
	if !strings.EqualFold(scheme, "bearer") {
		return "", ErrAuth
	}
	if params["realm"] != u.cfg.Realm {
		return "", fmt.Errorf("%w: %q", ErrRealm, params["realm"])
	}
	q := url.Values{}
	if s := params["service"]; s != "" {
		q.Set("service", s)
	}
	// The cache asks only for pull on the repository it is serving, whatever
	// scope the challenge named.
	q.Set("scope", scope)
	resp, err := u.send(ctx, http.MethodGet, u.cfg.Realm+"?"+q.Encode(), nil, "")
	if err != nil {
		return "", err
	}
	defer drain(resp)
	u.counters.TokenFetches.Add(1)
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("%w: token status %d", ErrAuth, resp.StatusCode)
	}
	var body struct {
		Token       string `json:"token"`
		AccessToken string `json:"access_token"`
		ExpiresIn   int    `json:"expires_in"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, maxTokenBody)).Decode(&body); err != nil {
		return "", fmt.Errorf("%w: %v", ErrAuth, err)
	}
	tok := body.Token
	if tok == "" {
		tok = body.AccessToken
	}
	if tok == "" {
		return "", ErrAuth
	}
	life := time.Duration(body.ExpiresIn) * time.Second
	if life < 60*time.Second {
		life = 60 * time.Second // the token spec's minimum
	}
	u.mu.Lock()
	if len(u.tokens) >= 1024 {
		clear(u.tokens) // bound the map; tokens are cheap to fetch again
	}
	u.tokens[scope] = token{value: tok, expires: time.Now().Add(life - 15*time.Second)}
	u.mu.Unlock()
	return tok, nil
}

// ParseChallenge splits a WWW-Authenticate value into its scheme and its
// parameters. Quoted values may hold commas and escaped characters.
func ParseChallenge(h string) (string, map[string]string) {
	params := map[string]string{}
	h = strings.TrimSpace(h)
	sp := strings.IndexByte(h, ' ')
	if sp < 0 {
		return h, params
	}
	scheme, rest := h[:sp], h[sp+1:]
	for {
		rest = strings.TrimLeft(rest, " ,")
		if rest == "" {
			break
		}
		eq := strings.IndexByte(rest, '=')
		if eq <= 0 {
			break
		}
		key := strings.ToLower(strings.TrimSpace(rest[:eq]))
		rest = rest[eq+1:]
		var val string
		if strings.HasPrefix(rest, `"`) {
			var b strings.Builder
			i := 1
			for ; i < len(rest) && rest[i] != '"'; i++ {
				if rest[i] == '\\' && i+1 < len(rest) {
					i++
				}
				b.WriteByte(rest[i])
			}
			if i >= len(rest) {
				break // unterminated quote: drop the parameter
			}
			val, rest = b.String(), rest[i+1:]
		} else {
			end := strings.IndexByte(rest, ',')
			if end < 0 {
				end = len(rest)
			}
			val, rest = strings.TrimSpace(rest[:end]), rest[end:]
		}
		if _, dup := params[key]; !dup {
			params[key] = val
		}
	}
	return scheme, params
}

func drain(resp *http.Response) {
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	_ = resp.Body.Close()
}

// redactURL drops the query, which holds signed download credentials.
func redactURL(u *url.URL) string {
	if u == nil {
		return "<bad url>"
	}
	return u.Scheme + "://" + u.Host + u.Path
}
