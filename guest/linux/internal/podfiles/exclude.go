//go:build unix

package podfiles

import (
	"io"
	"path"
	"strings"

	"github.com/iRavenIO/aviary/go/link"
)

// excludes names the files that a Mac would never let into a workspace. It follows Exclusions.swift
// (daemon/aviaryd/Workspace), whose list and rules it repeats. A clone holds them, so here they are only named.
type excludes struct{ patterns []string }

func newExcludes(patterns []string) (excludes, error) {
	var x excludes
	for _, p := range patterns {
		p = strings.TrimSpace(p)
		for strings.HasPrefix(p, "./") {
			p = p[2:]
		}
		p = strings.TrimRight(strings.TrimPrefix(p, "**/"), "/")
		if p == "" {
			continue
		}
		p = strings.ReplaceAll(strings.ToLower(p), "[!", "[^")
		if _, err := path.Match(p, "x"); err != nil {
			return x, fail(link.FailedRefused, "an exclude pattern that cannot be read")
		}
		x.patterns = append(x.patterns, p)
	}
	return x, nil
}

var plainEnv = map[string]bool{".env.example": true, ".env.sample": true, ".env.template": true}

func builtIn(name string) string {
	lower := strings.ToLower(name)
	switch {
	case lower == ".env", strings.HasPrefix(lower, ".env.") && !plainEnv[name]:
		return "an environment file"
	case lower == ".netrc", lower == ".git-credentials":
		return "a credentials file"
	}
	for _, s := range []string{".pem", ".key", ".p12", ".pfx", ".jks", ".keystore"} {
		if strings.HasSuffix(lower, s) {
			return "a key or certificate file"
		}
	}
	for _, p := range []string{"id_rsa", "id_ecdsa", "id_ed25519"} {
		if strings.HasPrefix(lower, p) {
			return "an SSH key"
		}
	}
	return ""
}

// reason says why the file at p is on the list, or "". open reads it, for the three names that count only
// with a token inside.
func (x excludes) reason(p string, open func() (io.ReadCloser, error)) string {
	parts := strings.Split(p, "/")
	name := parts[len(parts)-1]
	if why := builtIn(name); why != "" {
		return why
	}
	for i := range parts {
		for _, pattern := range x.patterns {
			text, rule := strings.ToLower(parts[i]), pattern
			if strings.Contains(rule, "/") {
				text, rule = strings.ToLower(strings.Join(parts[:i+1], "/")), strings.TrimPrefix(rule, "/")
			}
			if ok, _ := path.Match(rule, text); ok {
				return "matches an exclude pattern"
			}
		}
	}
	lower := strings.ToLower(name)
	if lower != ".npmrc" && lower != ".pypirc" && lower != ".yarnrc.yml" {
		return ""
	}
	const why, most = "holds an auth token", 1 << 20
	f, err := open()
	if err != nil {
		return "may hold an auth token"
	}
	defer func() { _ = f.Close() }()
	b, err := io.ReadAll(io.LimitReader(f, most+1))
	if err != nil || len(b) > most {
		return "may hold an auth token"
	}
	if hasToken(lower, string(b)) {
		return why
	}
	return ""
}

func hasToken(name, text string) bool {
	yaml := name == ".yarnrc.yml"
	if lower := strings.ToLower(text); yaml && (strings.Contains(lower, "npmauthtoken") || strings.Contains(lower, "npmauthident")) {
		return true
	}
	splitters := map[string]string{".npmrc": "=", ".pypirc": "=:", ".yarnrc.yml": ":"}[name]
	for _, line := range strings.FieldsFunc(text, func(r rune) bool { return r == '\n' || r == '\r' }) {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if yaml {
			line = strings.TrimPrefix(line, "- ")
		}
		at := strings.IndexAny(line, splitters)
		if at < 0 {
			continue
		}
		key, value := strings.ToLower(strings.TrimSpace(line[:at])), strings.TrimSpace(line[at+1:])
		if yaml {
			value, _, _ = strings.Cut(value, " #")
		}
		value = strings.Trim(value, "\"' \t")
		is := false
		switch name {
		case ".npmrc":
			is = strings.HasSuffix(key, "_authtoken") || strings.HasSuffix(key, "_auth") || strings.HasSuffix(key, "_password")
		case ".pypirc":
			is = key == "password" || key == "token"
		default:
			is = key == "npmpassword"
		}
		reference := strings.HasPrefix(value, "${") && strings.HasSuffix(value, "}") && !strings.Contains(value[2:], "${")
		if is && value != "" && !reference {
			return true
		}
	}
	return false
}
