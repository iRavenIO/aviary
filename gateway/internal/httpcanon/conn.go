package httpcanon

import (
	"strconv"
	"strings"

	"gitlab.com/koushamad/aviary/gateway/internal/policy"
)

// Conn is what the caller knows about the stream before the first request:
// facts from av-netstack and the TLS handshake, never from the request.
type Conn struct {
	// Scheme is "https" for a stream av-proxy terminated with TLS, "http"
	// otherwise.
	Scheme string
	// ServerName is the name every request on the stream must be for: the
	// TLS server name for https, the name av-netstack attached to the
	// synthetic address for http (survey G6). For a direct address it is
	// the address itself.
	//
	// Spec is silent on a stream with no name. The plainest reading of G6
	// (name, SNI and Host must be equal) is taken: the caller always passes
	// one, and an empty ServerName refuses every request.
	ServerName string
	// Port is the destination port of the stream.
	Port int
}

func defaultPort(scheme string) int {
	if scheme == "https" {
		return 443
	}
	return 80
}

// check returns the canonical server name.
func (c Conn) check() (string, error) {
	if c.Scheme != "http" && c.Scheme != "https" {
		return "", refuse(ReasonBadConn, "scheme")
	}
	if c.Port < 1 || c.Port > 65535 {
		return "", refuse(ReasonBadConn, "port")
	}
	name := c.ServerName
	if strings.Contains(name, ":") && !strings.HasPrefix(name, "[") {
		name = "[" + name + "]"
	}
	host, _, err := policy.CanonicalHost(name)
	if err != nil {
		return "", refuse(ReasonBadConn, "server name: "+err.Error())
	}
	return host, nil
}

// splitAuthority splits host[:port]. An IPv6 address must be in brackets.
// A colon with no port after it, a port with a sign or a leading space, and
// a port outside 1 to 65535 are refused. port is 0 when there is none.
func splitAuthority(a string) (string, int, bool) {
	host, rest := a, ""
	if strings.HasPrefix(a, "[") {
		end := strings.IndexByte(a, ']')
		if end < 0 {
			return "", 0, false
		}
		host, rest = a[:end+1], a[end+1:]
		if rest != "" && rest[0] != ':' {
			return "", 0, false
		}
	} else if i := strings.IndexByte(a, ':'); i >= 0 {
		host, rest = a[:i], a[i:]
	}
	if rest == "" {
		return host, 0, true
	}
	digits := rest[1:]
	if digits == "" || len(digits) > 5 {
		return "", 0, false
	}
	for i := 0; i < len(digits); i++ {
		if digits[i] < '0' || digits[i] > '9' {
			return "", 0, false
		}
	}
	p, err := strconv.Atoi(digits)
	if err != nil || p < 1 || p > 65535 {
		return "", 0, false
	}
	return host, p, true
}

// matchAuthority checks that an authority (a Host value, an absolute-form
// authority or :authority) names the stream's server and port. A missing
// port means the scheme's default port. It returns the reason to use for a
// mismatch, or nil.
func matchAuthority(a string, c Conn, connHost string, mismatch Reason) error {
	if a == "" {
		return refuse(ReasonBadHost, "empty")
	}
	h, port, ok := splitAuthority(a)
	if !ok {
		return refuse(ReasonBadHost, "port")
	}
	host, _, err := policy.CanonicalHost(h)
	if err != nil {
		return refuse(ReasonBadHost, err.Error())
	}
	if port == 0 {
		port = defaultPort(c.Scheme)
	}
	if host != connHost {
		return refuse(mismatch, "name")
	}
	if port != c.Port {
		return refuse(mismatch, "port")
	}
	return nil
}

// authority is the Host value the writer sends: the canonical host, in
// brackets for IPv6, with the port when it is not the scheme's default.
func authority(scheme, host string, port int) string {
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	if port == defaultPort(scheme) {
		return host
	}
	return host + ":" + strconv.Itoa(port)
}
