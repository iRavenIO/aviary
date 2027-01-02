package live

import (
	"net/url"
	"regexp"
	"strings"
)

const mostConfig = 1 << 20

var (
	section = regexp.MustCompile(`^\[([A-Za-z0-9.-]+)(?: "((?:[^"\\]|\\.)*)")?\]$`)
	setting = regexp.MustCompile(`^([A-Za-z][A-Za-z0-9-]*)\s*=\s*(.*)$`)
)

// shared are the settings of Git that the other side gets. None of them starts a program or holds a secret.
var shared = map[string]bool{
	"core.repositoryformatversion": true, "core.filemode": true, "core.bare": true, "core.autocrlf": true, "core.eol": true,
	"remote.fetch": true, "remote.url": true, "branch.remote": true, "branch.merge": true, "branch.rebase": true,
	"extensions.objectformat": true, "user.name": true, "user.email": true, "pull.rebase": true, "init.defaultbranch": true,
}

// shareable gives those lines of a configuration of Git that may go to the other side. What it does not read for certain it
// leaves out.
func shareable(text string) string {
	var out strings.Builder
	first, head, open := "", "", false
	for line := range strings.Lines(text) {
		line = strings.TrimSpace(line)
		if line == "" || line[0] == '#' || line[0] == ';' {
			continue
		}
		if line[0] == '[' {
			first, open = "", false
			if m := section.FindStringSubmatch(line); m != nil {
				first, head = strings.ToLower(m[1]), line
			}
			continue
		}
		m := setting.FindStringSubmatch(line)
		if m == nil || first == "" || !shared[first+"."+strings.ToLower(m[1])] || strings.ContainsAny(m[2], "\\\"#;") {
			continue
		}
		value := m[2]
		if first == "remote" && strings.EqualFold(m[1], "url") {
			if value = withoutUser(value); value == "" {
				continue
			}
		}
		if !open {
			out.WriteString(head + "\n")
			open = true
		}
		out.WriteString("\t" + m[1] + " = " + value + "\n")
	}
	return out.String()
}

// withoutUser takes a name and a password out of an address. "": it is none that the other side can use.
func withoutUser(address string) string {
	if !strings.Contains(address, "://") {
		if host, _, is := strings.Cut(address, ":"); is && strings.Contains(host, "@") && !strings.Contains(host, "/") {
			return address // git@host:path, which has no password
		}
		return "" // a folder of this machine, or a helper such as ext::
	}
	u, err := url.Parse(address)
	if err != nil {
		return ""
	}
	switch u.Scheme {
	case "https", "http":
		u.User = nil
	case "ssh":
		if u.User != nil {
			u.User = url.User(u.User.Username())
		}
	default:
		return ""
	}
	u.RawQuery, u.Fragment = "", ""
	return u.String()
}
