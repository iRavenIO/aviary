// Package seed renders the cloud-init NoCloud seed of a base image build.
//
// The templates live in imagebuilder/templates and ship in the app as
// Contents/Resources/cloud-init. Render reads them from the file system it is given, so the
// command and the tests use the same files.
package seed

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/url"
	"regexp"
	"strings"
	"text/template"
)

// Template file names inside the templates folder.
const (
	UserDataTemplate = "base-user-data.tmpl"
	MetaDataTemplate = "meta-data.tmpl"
)

// Names on the seed device and in the image that other parts of the build rely on.
const (
	// SeedLabel is the volume label cloud-init looks for.
	SeedLabel = "cidata"
	// GuestFileName is the name of the guest binary on the seed device. Task 25 writes the
	// binary under this name. The name on the seed.
	GuestFileName = "aviary-guest"
	// GuestPath is where the base build installs the guest binary.
	GuestPath = "/usr/local/libexec/aviary-guest"
	// ClaudeInstallScript downloads Claude Code's native binary at the pinned version, checks
	// it and installs it as /usr/local/bin/claude. The agent definition's
	// install script calls it with the version and it refuses any other version.
	// The script and its path.
	ClaudeInstallScript = "/usr/local/libexec/aviary-install-claude-code"
	// ClaudeBinaryPath is where the binary is installed, owned by root, mode 0755.
	ClaudeBinaryPath = "/usr/local/bin/claude"
	// CodexInstallScript downloads the pinned Codex tarball, checks its SHA-256, takes its one
	// member and installs it as CodexBinaryPath. The codex.json
	// install script calls it with the version and it refuses any other version.
	CodexInstallScript = "/usr/local/libexec/aviary-install-codex"
	// NodeInstallScript installs the Node.js tarball. Its path.
	NodeInstallScript = "/usr/local/libexec/aviary-install-node"
	// BrowserInstallScript installs the pinned Chromium and chrome-devtools-mcp, makes user
	// browser and its NSS database (agent browser tasks).
	BrowserInstallScript = "/usr/local/libexec/aviary-install-browser"
	// BaseBuildScript runs the base build once, from cloud-init's runcmd.
	BaseBuildScript = "/usr/local/libexec/aviary-base-build"
	// VersionPlaceholder is where the agent definition's install script takes the version,
	// as `${version}`.
	VersionPlaceholder = "${version}"
)

// Node holds the pinned Node.js LTS tarball. The product's values are
// in pins.go.
type Node struct {
	// Version without the leading v, for example the version printed by `node --version`
	// without its v. It must be release 22 or later.
	Version string
	// TarballURL is the official linux-arm64 tarball on the Node.js downloads.
	TarballURL string
	// SHA256 is the tarball's SHA-256 in lowercase hex.
	SHA256 string
}

// Chromium holds the pinned Chrome for Testing zip of the agent browser. The product's
// values are in pins.go.
type Chromium struct {
	// Version is the pinned build.
	Version string
	// URL is the linux-arm64 zip.
	URL string
	// SHA256 is the zip's SHA-256 in lowercase hex.
	SHA256 string
	// Size is the zip's size in bytes.
	Size int64
}

// ChromeDevtoolsMCP holds the pinned npm tarball of chrome-devtools-mcp.
type ChromeDevtoolsMCP struct {
	// Version is the pinned version.
	Version string
	// URL is the npm tarball.
	URL string
	// SHA256 is the tarball's SHA-256 in lowercase hex.
	SHA256 string
}

// ClaudeCode holds the pinned native binary of Claude Code.
// The guest does not run the upstream install script: it downloads the binary at
// the pinned version, checks it against the pinned SHA-256 and installs it. The product's
// values are in pins.go.
type ClaudeCode struct {
	// Version is the pinned version.
	Version string
	// BinaryURL is the address of the linux-arm64 binary of Version. Its path ends in
	// /<Version>/linux-arm64/claude, as ClaudeCodeBinaryURL builds it.
	BinaryURL string
	// BinarySHA256 is the binary's SHA-256 in lowercase hex.
	BinarySHA256 string
}

// Values are everything the templates take. Every field must be set, except the pin of the
// agent that is not chosen.
type Values struct {
	// Agent is the id of the agent the seed installs: AgentClaudeCode or AgentCodex. Only
	// that agent's install script and files are written.
	Agent string
	// ImageID is the base image's id, written to /etc/aviary/image.json for the guest's
	// hello. The file's format.
	ImageID string
	// InstanceID is cloud-init's instance id, for example the build id.
	InstanceID string
	// GuestUnit is the text of aviary-guest.service (guest/linux/packaging).
	GuestUnit string
	// Node is the pinned Node.js tarball.
	Node Node
	// ClaudeCode is the pinned native binary. Checked only for AgentClaudeCode.
	ClaudeCode ClaudeCode
	// Codex is the pinned tarball. Checked only for AgentCodex.
	Codex AgentPin
	// Chromium is the pinned browser build.
	Chromium Chromium
	// ChromeDevtoolsMCP is the pinned MCP server.
	ChromeDevtoolsMCP ChromeDevtoolsMCP
}

// Seed is the rendered seed content.
type Seed struct {
	UserData []byte
	MetaData []byte
}

var (
	idPattern          = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$`)
	sha256Pattern      = regexp.MustCompile(`^[0-9a-f]{64}$`)
	nodePattern        = regexp.MustCompile(`^(2[2-9]|[3-9][0-9])\.[0-9]+\.[0-9]+$`)
	chromiumPattern    = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$`)
	pinnedPattern      = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$`)
	memberPattern      = regexp.MustCompile(`^[a-z0-9][a-z0-9_.-]{0,127}$`)
	errValueNotSet     = errors.New("is not set")
	errValueNotAllowed = errors.New("is not allowed")
)

// Validate checks every value. An unset value is an error that names the field.
func (v Values) Validate() error {
	var errs []error
	check := func(field string, err error) {
		if err != nil {
			errs = append(errs, fmt.Errorf("seed: %s %w", field, err))
		}
	}
	check("ImageID", matches(v.ImageID, idPattern))
	check("InstanceID", matches(v.InstanceID, idPattern))
	check("GuestUnit", guestUnit(v.GuestUnit))
	check("Node.Version", matches(v.Node.Version, nodePattern))
	check("Node.TarballURL", httpsURL(v.Node.TarballURL))
	check("Node.SHA256", matches(v.Node.SHA256, sha256Pattern))
	check("Chromium.Version", matches(v.Chromium.Version, chromiumPattern))
	check("Chromium.URL", httpsURL(v.Chromium.URL))
	check("Chromium.SHA256", matches(v.Chromium.SHA256, sha256Pattern))
	if v.Chromium.Size <= 0 {
		check("Chromium.Size", errValueNotSet)
	}
	check("ChromeDevtoolsMCP.Version", matches(v.ChromeDevtoolsMCP.Version, pinnedPattern))
	check("ChromeDevtoolsMCP.URL", httpsURL(v.ChromeDevtoolsMCP.URL))
	check("ChromeDevtoolsMCP.SHA256", matches(v.ChromeDevtoolsMCP.SHA256, sha256Pattern))
	switch v.Agent {
	case AgentClaudeCode:
		c := v.ClaudeCode
		check("ClaudeCode.Version", matches(c.Version, pinnedPattern))
		check("ClaudeCode.BinaryURL", binaryURL(c.BinaryURL, c.Version))
		check("ClaudeCode.BinarySHA256", matches(c.BinarySHA256, sha256Pattern))
	case AgentCodex:
		c := v.Codex
		check("Codex.Version", matches(c.Version, pinnedPattern))
		check("Codex.Member", matches(c.Member, memberPattern))
		check("Codex.URL", tarballURL(c.URL, c.Version, c.Member))
		check("Codex.SHA256", matches(c.SHA256, sha256Pattern))
		check("Codex.BinaryPath", exactly(c.BinaryPath, CodexBinaryPath))
		check("Codex.Host.Member", matches(c.Host.Member, memberPattern))
		check("Codex.Host.URL", tarballURL(c.Host.URL, c.Version, c.Host.Member))
		check("Codex.Host.SHA256", matches(c.Host.SHA256, sha256Pattern))
		check("Codex.Host.BinaryPath", exactly(c.Host.BinaryPath, CodexHostBinaryPath))
	case "":
		check("Agent", errValueNotSet)
	default:
		check("Agent", fmt.Errorf("%w: %q", errValueNotAllowed, v.Agent))
	}
	return errors.Join(errs...)
}

func matches(s string, re *regexp.Regexp) error {
	if s == "" {
		return errValueNotSet
	}
	if !re.MatchString(s) {
		return fmt.Errorf("%w: %q", errValueNotAllowed, s)
	}
	return nil
}

func oneLine(s string) error {
	if strings.TrimSpace(s) == "" {
		return errValueNotSet
	}
	for _, r := range s {
		if r < 0x20 || r == 0x7f {
			return fmt.Errorf("%w: it holds a control character", errValueNotAllowed)
		}
	}
	return nil
}

func httpsURL(s string) error {
	if err := oneLine(s); err != nil {
		return err
	}
	u, err := url.Parse(s)
	if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil || strings.ContainsAny(s, " '\"") {
		return fmt.Errorf("%w: %q is not a plain https address", errValueNotAllowed, s)
	}
	return nil
}

// binaryURL checks a plain https address whose path names the version's linux-arm64 binary,
// so the address and the pinned version cannot drift apart.
func binaryURL(s, version string) error {
	if err := httpsURL(s); err != nil {
		return err
	}
	u, _ := url.Parse(s)
	if u.RawQuery != "" || u.Fragment != "" || version == "" ||
		!strings.HasSuffix(u.Path, "/"+version+"/linux-arm64/claude") {
		return fmt.Errorf("%w: %q is not the linux-arm64 binary of version %q", errValueNotAllowed, s, version)
	}
	return nil
}

// tarballURL checks a plain https address whose path ends in v<version>/<member>.tar.gz, so
// the address, the version and the member cannot drift apart.
func tarballURL(s, version, member string) error {
	if err := httpsURL(s); err != nil {
		return err
	}
	u, _ := url.Parse(s)
	if u.RawQuery != "" || u.Fragment != "" || version == "" || member == "" ||
		!strings.HasSuffix(u.Path, "v"+version+"/"+member+".tar.gz") {
		return fmt.Errorf("%w: %q is not the tarball %s.tar.gz of version %q", errValueNotAllowed, s, member, version)
	}
	return nil
}

func exactly(s, want string) error {
	if s == "" {
		return errValueNotSet
	}
	if s != want {
		return fmt.Errorf("%w: %q, only %q", errValueNotAllowed, s, want)
	}
	return nil
}

func guestUnit(s string) error {
	if strings.TrimSpace(s) == "" {
		return errValueNotSet
	}
	// The unit must run the binary where the seed installs it.
	for _, l := range strings.Split(s, "\n") {
		l = strings.TrimSpace(l)
		if l == "ExecStart="+GuestPath || strings.HasPrefix(l, "ExecStart="+GuestPath+" ") {
			return nil
		}
	}
	return fmt.Errorf("%w: the unit has no line ExecStart=%s", errValueNotAllowed, GuestPath)
}

// Render checks the values and renders user-data and meta-data from the templates in
// templates. A missing key or an unset value is an error.
func Render(templates fs.FS, v Values) (Seed, error) {
	if err := v.Validate(); err != nil {
		return Seed{}, err
	}
	var t *template.Template
	funcs := template.FuncMap{
		"shq":    shellQuote,
		"indent": indent,
		"json":   jsonString,
		"include": func(name string, data any) (string, error) {
			var b strings.Builder
			if err := t.ExecuteTemplate(&b, name, data); err != nil {
				return "", err
			}
			return b.String(), nil
		},
	}
	t = template.New("seed").Funcs(funcs).Option("missingkey=error")
	if _, err := t.ParseFS(templates, UserDataTemplate, MetaDataTemplate); err != nil {
		return Seed{}, fmt.Errorf("seed: read templates: %w", err)
	}
	var s Seed
	for _, out := range []struct {
		name string
		dst  *[]byte
	}{{UserDataTemplate, &s.UserData}, {MetaDataTemplate, &s.MetaData}} {
		var b strings.Builder
		if err := t.ExecuteTemplate(&b, out.name, v); err != nil {
			return Seed{}, fmt.Errorf("seed: render %s: %w", out.name, err)
		}
		*out.dst = []byte(b.String())
	}
	return s, nil
}

// shellQuote quotes s for a POSIX shell as one word.
func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// indent puts n spaces before every line that is not empty, for a YAML block scalar. One
// trailing newline of s is dropped, because the template line supplies it.
func indent(n int, s string) string {
	pad := strings.Repeat(" ", n)
	lines := strings.Split(strings.TrimSuffix(s, "\n"), "\n")
	for i, l := range lines {
		if l != "" {
			lines[i] = pad + l
		}
	}
	return strings.Join(lines, "\n")
}

func jsonString(s string) (string, error) {
	b, err := json.Marshal(s)
	return string(b), err
}
