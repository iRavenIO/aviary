package seed

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"testing/fstest"
)

var update = flag.Bool("update", false, "rewrite the golden files in testdata")

// templatesDir is the real templates folder, which ships in the app.
const templatesDir = "../../templates"

// The packages without mise.
var basePackages = []string{
	"git", "build-essential", "curl", "ca-certificates", "python3", "python3-venv",
	"python3-pip", "unzip", "jq", "ripgrep", "sudo",
}

const fixtureUnit = `[Unit]
Description=Fixture guest unit

[Service]
ExecStart=/usr/local/libexec/aviary-guest
`

// fixtureValues are obviously fake values. The real ones are read from the official
// documentation before a release.
func fixtureValues() Values {
	return Values{
		ImageID:    "base-fixture-1",
		InstanceID: "build_01FIXTURE",
		GuestUnit:  fixtureUnit,
		Agent:      AgentClaudeCode,
		Node: Node{
			Version:    "22.0.1",
			TarballURL: "https://node-fixture.example/node-fixture-linux-arm64.tar.xz",
			SHA256:     strings.Repeat("ab", 32),
		},
		Chromium: Chromium{
			Version: "161.0.0.1",
			URL:     "https://chromium-fixture.example/161.0.0.1/linux-arm64/chrome-linux-arm64.zip",
			SHA256:  strings.Repeat("ef", 32),
			Size:    1234,
		},
		ChromeDevtoolsMCP: ChromeDevtoolsMCP{
			Version: "1.0.0",
			URL:     "https://mcp-fixture.example/chrome-devtools-mcp-1.0.0.tgz",
			SHA256:  strings.Repeat("12", 32),
		},
		ClaudeCode: ClaudeCode{
			Version:      "0.0.1",
			BinaryURL:    "https://claude-fixture.example/releases/0.0.1/linux-arm64/claude",
			BinarySHA256: strings.Repeat("cd", 32),
		},
	}
}

func render(t *testing.T, v Values) Seed {
	t.Helper()
	s, err := Render(os.DirFS(templatesDir), v)
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	return s
}

func TestGolden(t *testing.T) {
	s := render(t, fixtureValues())
	for _, g := range []struct {
		file string
		got  []byte
	}{{"user-data.golden", s.UserData}, {"meta-data.golden", s.MetaData}} {
		p := filepath.Join("testdata", g.file)
		if *update {
			if err := os.WriteFile(p, g.got, 0o644); err != nil {
				t.Fatal(err)
			}
			continue
		}
		want, err := os.ReadFile(p)
		if err != nil {
			t.Fatalf("read %s (run go test -update to write it): %v", p, err)
		}
		if !bytes.Equal(g.got, want) {
			t.Errorf("%s differs from the rendered output; run go test -update and review the diff", p)
		}
	}
}

func TestMetaData(t *testing.T) {
	s := render(t, fixtureValues())
	want := "instance-id: build_01FIXTURE\nlocal-hostname: aviary\n"
	if string(s.MetaData) != want {
		t.Errorf("meta-data = %q, want %q", s.MetaData, want)
	}
}

// writeFile returns the content, owner and permissions of a write_files entry.
func writeFile(t *testing.T, userData []byte, path string) (content, owner, perms string) {
	t.Helper()
	lines := strings.Split(string(userData), "\n")
	start := -1
	for i, l := range lines {
		if l == "  - path: "+path {
			start = i
			break
		}
	}
	if start < 0 {
		t.Fatalf("write_files has no entry for %s", path)
	}
	var body []string
	inContent := false
	for _, l := range lines[start+1:] {
		if inContent {
			if l == "" || strings.HasPrefix(l, "      ") {
				body = append(body, strings.TrimPrefix(l, "      "))
				continue
			}
			break
		}
		switch {
		case strings.HasPrefix(l, "    owner: "):
			owner = strings.TrimPrefix(l, "    owner: ")
		case strings.HasPrefix(l, "    permissions: "):
			perms = strings.TrimPrefix(l, "    permissions: ")
		case l == "    content: |":
			inContent = true
		case !strings.HasPrefix(l, "    "):
			t.Fatalf("entry %s has no content", path)
		}
	}
	for len(body) > 0 && body[len(body)-1] == "" {
		body = body[:len(body)-1]
	}
	return strings.Join(body, "\n") + "\n", owner, perms
}

// section returns the lines of a top-level YAML key up to the next top-level key.
func section(t *testing.T, userData []byte, key string) string {
	t.Helper()
	lines := strings.Split(string(userData), "\n")
	var out []string
	in := false
	for _, l := range lines {
		if in {
			if l != "" && !strings.HasPrefix(l, " ") && !strings.HasPrefix(l, "#") {
				break
			}
			out = append(out, l)
			continue
		}
		if l == key+":" {
			in = true
		}
	}
	if !in {
		t.Fatalf("user-data has no %s section", key)
	}
	return strings.Join(out, "\n")
}

// commands returns the script's lines without comments, blank lines and the shebang.
func commands(script string) []string {
	var out []string
	for _, l := range strings.Split(script, "\n") {
		l = strings.TrimSpace(l)
		if l == "" || strings.HasPrefix(l, "#") {
			continue
		}
		out = append(out, l)
	}
	return out
}

func indexOf(t *testing.T, lines []string, want string) int {
	t.Helper()
	for i, l := range lines {
		if l == want {
			return i
		}
	}
	t.Fatalf("the script has no line %q", want)
	return -1
}

func TestEveryItemIsPresent(t *testing.T) {
	v := fixtureValues()
	s := render(t, v)
	ud := s.UserData

	if !bytes.HasPrefix(ud, []byte("#cloud-config\n")) {
		t.Fatal("user-data does not start with #cloud-config")
	}

	t.Run("getty masked in bootcmd", func(t *testing.T) {
		if !strings.Contains(section(t, ud, "bootcmd"), "- systemctl mask serial-getty@hvc0.service") {
			t.Error("bootcmd does not mask serial-getty@hvc0.service")
		}
	})

	t.Run("only user agent, uid 1000, bash, no sudo", func(t *testing.T) {
		users := section(t, ud, "users")
		want := "  - name: agent\n    uid: 1000\n    shell: /bin/bash\n    lock_passwd: true"
		if strings.TrimSpace(users) != strings.TrimSpace(want) {
			t.Errorf("users section = %q, want %q", users, want)
		}
		if strings.Contains(users, "default") || strings.Contains(users, "sudo") || strings.Contains(users, "groups") {
			t.Error("users section has a default user, sudo or groups")
		}
	})

	build, owner, perms := writeFile(t, ud, BaseBuildScript)
	if owner != "root:root" || perms != "'0755'" {
		t.Errorf("base build script owner %s mode %s", owner, perms)
	}
	cmds := commands(build)

	t.Run("runcmd runs the base build", func(t *testing.T) {
		if strings.TrimSpace(section(t, ud, "runcmd")) != "- ["+BaseBuildScript+"]" {
			t.Errorf("runcmd = %q", section(t, ud, "runcmd"))
		}
		if !strings.HasPrefix(build, "#!/bin/bash\n") {
			t.Error("the base build script has no bash shebang on its first line")
		}
		indexOf(t, cmds, "set -euo pipefail")
		indexOf(t, cmds, "exec > /dev/hvc0 2>&1")
	})

	t.Run("packages of 8.3 step 5", func(t *testing.T) {
		var line string
		for _, c := range cmds {
			if strings.HasPrefix(c, "apt-get install ") {
				line = c
			}
		}
		fields := strings.Fields(line)
		for _, p := range basePackages {
			found := false
			for _, f := range fields {
				found = found || f == p
			}
			if !found {
				t.Errorf("apt-get install does not install %s", p)
			}
		}
	})

	t.Run("Node.js from the pinned tarball", func(t *testing.T) {
		script, _, perms := writeFile(t, ud, NodeInstallScript)
		if perms != "'0755'" {
			t.Errorf("mode %s", perms)
		}
		for _, want := range []string{
			"url='" + v.Node.TarballURL + "'",
			"want='" + v.Node.SHA256 + "'",
			`if [ "$version" != 'v22.0.1' ]; then`,
		} {
			indexOf(t, commands(script), want)
		}
		// The host runs it as a build step, after the build CA is in place.
		for _, l := range cmds {
			if l == NodeInstallScript {
				t.Error("cloud-init runs the Node.js install before the guest has the build CA")
			}
		}
	})

	t.Run("Claude Code as the pinned native binary", func(t *testing.T) {
		script, owner, perms := writeFile(t, ud, ClaudeInstallScript)
		if owner != "root:root" || perms != "'0755'" {
			t.Errorf("owner %s mode %s", owner, perms)
		}
		sc := commands(script)
		for _, want := range []string{
			"pinned='0.0.1'",
			"url='" + v.ClaudeCode.BinaryURL + "'",
			"want='" + v.ClaudeCode.BinarySHA256 + "'",
			`install -o root -g root -m 0755 "$stage/claude" ` + ClaudeBinaryPath,
		} {
			indexOf(t, sc, want)
		}
		if strings.Contains(script, "bash \"$stage") || strings.Contains(script, "install.sh") {
			t.Error("the install step runs an installer script")
		}
		for _, l := range cmds {
			if strings.HasPrefix(l, ClaudeInstallScript) {
				t.Error("cloud-init runs the agent install before the guest has the build CA")
			}
		}
	})

	t.Run("console=hvc0 and update-grub", func(t *testing.T) {
		grub, owner, _ := writeFile(t, ud, "/etc/default/grub.d/99-aviary-console.cfg")
		if !regexp.MustCompile(`(?m)^GRUB_CMDLINE_LINUX_DEFAULT=".*\bconsole=hvc0\b.*"$`).MatchString(grub) || owner != "root:root" {
			t.Errorf("grub drop-in = %q", grub)
		}
		indexOf(t, cmds, "update-grub")
	})

	t.Run("aviary-guest from the seed with its unit enabled", func(t *testing.T) {
		unit, owner, perms := writeFile(t, ud, "/etc/systemd/system/aviary-guest.service")
		if unit != fixtureUnit || owner != "root:root" || perms != "'0644'" {
			t.Errorf("unit = %q owner %s mode %s", unit, owner, perms)
		}
		mount := indexOf(t, cmds, `mount -o ro /dev/disk/by-label/`+SeedLabel+` "$seed"`)
		inst := indexOf(t, cmds, `install -o root -g root -m 0755 "$seed/`+GuestFileName+`" `+GuestPath)
		enable := indexOf(t, cmds, "systemctl enable aviary-guest.service")
		if mount >= inst || inst >= enable {
			t.Error("the guest is not mounted, installed and enabled in that order")
		}
	})

	t.Run("minimal managed settings, root owned 0644", func(t *testing.T) {
		content, owner, perms := writeFile(t, ud, "/etc/claude-code/managed-settings.json")
		if owner != "root:root" || perms != "'0644'" {
			t.Errorf("managed settings owner %s mode %s", owner, perms)
		}
		var got map[string]any
		if err := json.Unmarshal([]byte(content), &got); err != nil {
			t.Fatalf("managed settings are not JSON: %v", err)
		}
		want := map[string]any{"env": map[string]any{"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}}
		gotJSON, _ := json.Marshal(got)
		wantJSON, _ := json.Marshal(want)
		if !bytes.Equal(gotJSON, wantJSON) {
			t.Errorf("managed settings = %s, want %s", gotJSON, wantJSON)
		}
	})

	// The guest writes /etc/gitconfig at run start, when the run has no SSH socket.
	t.Run("no git configuration in the image", func(t *testing.T) {
		if bytes.Contains(ud, []byte("/etc/gitconfig")) || bytes.Contains(ud, []byte("insteadOf")) {
			t.Error("the image writes a system git configuration")
		}
	})

	t.Run("image id for hello", func(t *testing.T) {
		content, _, _ := writeFile(t, ud, "/etc/aviary/image.json")
		var got map[string]string
		if err := json.Unmarshal([]byte(content), &got); err != nil || got["imageId"] != v.ImageID || len(got) != 1 {
			t.Errorf("image.json = %q (%v)", content, err)
		}
	})

	t.Run("removals, apport and cloud-init", func(t *testing.T) {
		indexOf(t, cmds, "apt-get purge -y snapd unattended-upgrades pollinate")
		indexOf(t, cmds, "systemctl mask apport.service")
		indexOf(t, cmds, "touch /etc/cloud/cloud-init.disabled")
	})

	t.Run("aviary-guest starts last", func(t *testing.T) {
		if last := cmds[len(cmds)-1]; last != "systemctl start --no-block aviary-guest.service" {
			t.Errorf("last command = %q", last)
		}
	})

	t.Run("steps in the order of 8.3", func(t *testing.T) {
		order := []string{
			"apt-get update",
			"update-grub",
			"systemctl enable aviary-guest.service",
			"apt-get purge -y snapd unattended-upgrades pollinate",
			"touch /etc/cloud/cloud-init.disabled",
			"systemctl start --no-block aviary-guest.service",
		}
		prev := -1
		for _, c := range order {
			i := indexOf(t, cmds, c)
			if i <= prev {
				t.Errorf("%q is out of order", c)
			}
			prev = i
		}
	})
}

var miseWord = regexp.MustCompile(`(?i)mise`)

func TestNoNpmInstallAndNoMise(t *testing.T) {
	s := render(t, fixtureValues())
	sources := map[string][]byte{"user-data": s.UserData, "meta-data": s.MetaData}
	for _, name := range []string{UserDataTemplate, MetaDataTemplate} {
		b, err := os.ReadFile(filepath.Join(templatesDir, name))
		if err != nil {
			t.Fatal(err)
		}
		sources[name] = b
	}
	for name, b := range sources {
		// The one allowed npm install is the browser script's local, checksummed MCP tarball.
		b = bytes.ReplaceAll(b, []byte(`npm install -g --ignore-scripts "$stage/chrome-devtools-mcp.tgz"`), nil)
		if bytes.Contains(b, []byte("npm install")) || bytes.Contains(b, []byte("npm i ")) {
			t.Errorf("%s contains an npm install", name)
		}
		if miseWord.Match(b) {
			t.Errorf("%s mentions mise", name)
		}
	}
}

func TestUnsetValueFails(t *testing.T) {
	cases := map[string]func(*Values){
		"ImageID":                   func(v *Values) { v.ImageID = "" },
		"InstanceID":                func(v *Values) { v.InstanceID = "" },
		"GuestUnit":                 func(v *Values) { v.GuestUnit = "" },
		"Node.Version":              func(v *Values) { v.Node.Version = "" },
		"Node.TarballURL":           func(v *Values) { v.Node.TarballURL = "" },
		"Node.SHA256":               func(v *Values) { v.Node.SHA256 = "" },
		"Chromium.Version":          func(v *Values) { v.Chromium.Version = "" },
		"Chromium.URL":              func(v *Values) { v.Chromium.URL = "" },
		"Chromium.SHA256":           func(v *Values) { v.Chromium.SHA256 = "" },
		"Chromium.Size":             func(v *Values) { v.Chromium.Size = 0 },
		"ChromeDevtoolsMCP.Version": func(v *Values) { v.ChromeDevtoolsMCP.Version = "" },
		"ChromeDevtoolsMCP.URL":     func(v *Values) { v.ChromeDevtoolsMCP.URL = "" },
		"ChromeDevtoolsMCP.SHA256":  func(v *Values) { v.ChromeDevtoolsMCP.SHA256 = "" },
		"ClaudeCode.Version":        func(v *Values) { v.ClaudeCode.Version = "" },
		"ClaudeCode.BinaryURL":      func(v *Values) { v.ClaudeCode.BinaryURL = "" },
		"ClaudeCode.BinarySHA256":   func(v *Values) { v.ClaudeCode.BinarySHA256 = "" },
	}
	for field, unset := range cases {
		t.Run(field, func(t *testing.T) {
			v := fixtureValues()
			unset(&v)
			_, err := Render(os.DirFS(templatesDir), v)
			if err == nil || !strings.Contains(err.Error(), field+" is not set") {
				t.Errorf("Render with %s unset: err = %v", field, err)
			}
		})
	}
	if _, err := Render(os.DirFS(templatesDir), Values{}); err == nil {
		t.Error("Render with no values succeeded")
	}
}

func TestBadValuesAreRefused(t *testing.T) {
	cases := map[string]func(*Values){
		"Node over http":        func(v *Values) { v.Node.TarballURL = "http://node-fixture.example/n.tar.xz" },
		"Node 20":               func(v *Values) { v.Node.Version = "20.1.0" },
		"Node with a leading v": func(v *Values) { v.Node.Version = "v22.0.1" },
		"short Node SHA-256":    func(v *Values) { v.Node.SHA256 = "abcd" },
		"upper case SHA-256":    func(v *Values) { v.ClaudeCode.BinarySHA256 = strings.Repeat("AB", 32) },
		"unpinned Claude Code":  func(v *Values) { v.ClaudeCode.Version = "<pinned>" },
		"Claude Code latest":    func(v *Values) { v.ClaudeCode.Version = "latest" },
		"binary over http": func(v *Values) {
			v.ClaudeCode.BinaryURL = "http://claude-fixture.example/releases/0.0.1/linux-arm64/claude"
		},
		"binary with a quote": func(v *Values) {
			v.ClaudeCode.BinaryURL = "https://claude-fixture.example/rel'eases/0.0.1/linux-arm64/claude"
		},
		"binary of another version": func(v *Values) {
			v.ClaudeCode.BinaryURL = "https://claude-fixture.example/releases/0.0.2/linux-arm64/claude"
		},
		"binary of another platform": func(v *Values) {
			v.ClaudeCode.BinaryURL = "https://claude-fixture.example/releases/0.0.1/linux-x64/claude"
		},
		"binary with a query": func(v *Values) {
			v.ClaudeCode.BinaryURL = "https://claude-fixture.example/releases/0.0.1/linux-arm64/claude?x=1"
		},
		"binary address over two lines": func(v *Values) {
			v.ClaudeCode.BinaryURL = "https://claude-fixture.example/\n0.0.1/linux-arm64/claude"
		},
		"image id with a quote":           func(v *Values) { v.ImageID = `base"1` },
		"instance id with a newline":      func(v *Values) { v.InstanceID = "build\nx" },
		"guest unit without an ExecStart": func(v *Values) { v.GuestUnit = "[Unit]\n" },
		"guest unit with another binary": func(v *Values) {
			v.GuestUnit = "[Service]\nExecStart=/usr/local/bin/aviary-guest\n"
		},
		"guest unit with a longer path": func(v *Values) {
			v.GuestUnit = "[Service]\nExecStart=" + GuestPath + "-old\n"
		},
	}
	for name, change := range cases {
		t.Run(name, func(t *testing.T) {
			v := fixtureValues()
			change(&v)
			if _, err := Render(os.DirFS(templatesDir), v); err == nil {
				t.Error("Render accepted the value")
			}
		})
	}
}

func TestMissingKeyFails(t *testing.T) {
	fsys := fstest.MapFS{
		UserDataTemplate: {Data: []byte("#cloud-config\n{{.NoSuchValue}}\n")},
		MetaDataTemplate: {Data: []byte("instance-id: {{.InstanceID}}\n")},
	}
	if _, err := Render(fsys, fixtureValues()); err == nil {
		t.Error("a template that uses an unknown value rendered")
	}
	if _, err := Render(fstest.MapFS{}, fixtureValues()); err == nil {
		t.Error("Render without templates succeeded")
	}
}

// TestAgentDefinitionCallsTheInstallScript checks the seam with the agent definition that
// ships in the app: its install script calls the script this seed writes, with the version,
// and its version is the pinned one, or the placeholder while Claude Code is not pinned.
func TestAgentDefinitionCallsTheInstallScript(t *testing.T) {
	b, err := os.ReadFile("../../../apps/Aviary/Resources/agents/claude-code.json")
	if err != nil {
		t.Fatal(err)
	}
	var def struct {
		Install struct {
			Script  string `json:"script"`
			Version string `json:"version"`
			Verify  string `json:"verify"`
		} `json:"install"`
	}
	if err := json.Unmarshal(b, &def); err != nil {
		t.Fatal(err)
	}
	if def.Install.Script != ClaudeInstallScript+" "+VersionPlaceholder {
		t.Errorf("install.script = %q, want %q", def.Install.Script, ClaudeInstallScript+" "+VersionPlaceholder)
	}
	if bytes.Contains(b, []byte("npm")) {
		t.Error("the agent definition still mentions npm")
	}
	if def.Install.Verify != "claude --version" {
		t.Errorf("install.verify = %q", def.Install.Verify)
	}
	want := ClaudeCodeVersion
	if want == "" {
		want = "<pinned>"
	}
	if def.Install.Version != want {
		t.Errorf("install.version = %q, want %q (the pin in pins.go)", def.Install.Version, want)
	}
}

// TestUserDataIsYAML parses the output with a YAML parser when the Mac has one.
func TestUserDataIsYAML(t *testing.T) {
	// A Claude Code seed has fourteen write_files entries, a Codex seed thirteen: no managed
	// settings, and the Codex install script in place of the Claude Code one. Both have the
	// sudo front, the registry mirror and the container environment.
	for _, c := range []struct {
		name  string
		v     Values
		files string
	}{{"claude-code", fixtureValues(), "14"}, {"codex", codexValues(), "13"}} {
		t.Run(c.name, func(t *testing.T) { userDataIsYAML(t, c.v, c.files) })
	}
}

func userDataIsYAML(t *testing.T, v Values, files string) {
	s := render(t, v)
	p := filepath.Join(t.TempDir(), "user-data")
	if err := os.WriteFile(p, s.UserData, 0o600); err != nil {
		t.Fatal(err)
	}
	parsers := [][]string{
		{"ruby", "-ryaml", "-e", "d = YAML.safe_load(File.read(ARGV[0])); exit(d.is_a?(Hash) && d['users'][0]['uid'] == 1000 && d['write_files'].length == " + files + " ? 0 : 3)", p},
		{"python3", "-c", "import sys, yaml; d = yaml.safe_load(open(sys.argv[1])); sys.exit(0 if d['users'][0]['uid'] == 1000 and len(d['write_files']) == " + files + " else 3)", p},
	}
	for _, args := range parsers {
		if _, err := exec.LookPath(args[0]); err != nil {
			continue
		}
		out, err := exec.Command(args[0], args[1:]...).CombinedOutput()
		if err == nil {
			return
		}
		if ee, ok := err.(*exec.ExitError); ok && ee.ExitCode() == 3 {
			t.Fatalf("%s parsed user-data to an unexpected value", args[0])
		}
		if strings.Contains(string(out), "No module named") || strings.Contains(string(out), "cannot load such file") {
			continue
		}
		t.Fatalf("%s could not parse user-data: %v\n%s", args[0], err, out)
	}
	t.Skip("no YAML parser on this Mac")
}

// stubs makes a folder of fake commands for running an install script on the Mac. Each stub
// appends its name and arguments to the log.
func stubs(t *testing.T, scripts map[string]string) (dir, log string) {
	t.Helper()
	dir = t.TempDir()
	log = filepath.Join(dir, "calls.log")
	write := func(name, body string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/bash\n"+body), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	// sha256sum is not on macOS; shasum prints the same format.
	write("sha256sum", `exec shasum -a 256 "$@"`+"\n")
	for _, name := range []string{"install", "tar", "ln"} {
		write(name, `echo "`+name+` $*" >> "$STUB_LOG"`+"\n")
	}
	for name, body := range scripts {
		write(name, body)
	}
	return dir, log
}

// curlStub writes the file named by $STUB_DOWNLOAD to the path after --output and logs the
// address, its last argument.
const curlStub = `out=
url=
while [ "$#" -gt 0 ]; do
  if [ "$1" = --output ]; then out=$2; shift; fi
  url=$1
  shift
done
echo "curl $url" >> "$STUB_LOG"
cp "$STUB_DOWNLOAD" "$out"
`

func runScript(t *testing.T, script, stubDir, log, download string, args ...string) (string, error) {
	t.Helper()
	p := filepath.Join(t.TempDir(), "script")
	if err := os.WriteFile(p, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("/bin/bash", append([]string{p}, args...)...)
	cmd.Env = []string{
		"PATH=" + stubDir + ":/usr/bin:/bin",
		"STUB_LOG=" + log,
		"STUB_DOWNLOAD=" + download,
		"TMPDIR=" + t.TempDir(),
	}
	out, err := cmd.CombinedOutput()
	return string(out), err
}

func sha256Hex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func readLog(t *testing.T, log string) string {
	t.Helper()
	b, err := os.ReadFile(log)
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return string(b)
}

func TestClaudeInstallScript(t *testing.T) {
	binary := filepath.Join(t.TempDir(), "claude")
	content := []byte("fixture claude binary\n")
	if err := os.WriteFile(binary, content, 0o644); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name      string
		sha       string
		arg       []string
		wantOK    bool
		installed bool
	}{
		{"matching SHA-256", sha256Hex(content), []string{"0.0.1"}, true, true},
		{"SHA-256 differs", sha256Hex([]byte("another binary")), []string{"0.0.1"}, false, false},
		{"another version", sha256Hex(content), []string{"0.0.2"}, false, false},
		{"no version", sha256Hex(content), nil, false, false},
		{"two versions", sha256Hex(content), []string{"0.0.1", "0.0.1"}, false, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			v := fixtureValues()
			v.ClaudeCode.BinarySHA256 = c.sha
			script, _, _ := writeFile(t, render(t, v).UserData, ClaudeInstallScript)
			dir, log := stubs(t, map[string]string{"curl": curlStub})
			out, err := runScript(t, script, dir, log, binary, c.arg...)
			if (err == nil) != c.wantOK {
				t.Fatalf("exit error = %v, want success %v\n%s", err, c.wantOK, out)
			}
			calls := readLog(t, log)
			if got := strings.Contains(calls, "install -o root -g root -m 0755 ") && strings.Contains(calls, " "+ClaudeBinaryPath); got != c.installed {
				t.Errorf("binary installed = %v, want %v\ncalls:\n%s", got, c.installed, calls)
			}
			if c.wantOK && !strings.Contains(calls, "curl "+v.ClaudeCode.BinaryURL+"\n") {
				t.Errorf("curl did not fetch the pinned binary\ncalls:\n%s", calls)
			}
		})
	}
}

func TestNodeInstallScript(t *testing.T) {
	tarball := filepath.Join(t.TempDir(), "node.tar")
	content := []byte("fixture node tarball\n")
	if err := os.WriteFile(tarball, content, 0o644); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name     string
		sha      string
		reports  string
		wantOK   bool
		unpacked bool
	}{
		{"matching SHA-256", sha256Hex(content), "v22.0.1", true, true},
		{"SHA-256 differs", sha256Hex([]byte("another tarball")), "v22.0.1", false, false},
		{"node reports another version", sha256Hex(content), "v22.0.2", false, true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			v := fixtureValues()
			v.Node.SHA256 = c.sha
			script, _, _ := writeFile(t, render(t, v).UserData, NodeInstallScript)
			dir, log := stubs(t, map[string]string{"curl": curlStub, "node": "echo " + c.reports + "\n"})
			out, err := runScript(t, script, dir, log, tarball)
			if (err == nil) != c.wantOK {
				t.Fatalf("exit error = %v, want success %v\n%s", err, c.wantOK, out)
			}
			calls := readLog(t, log)
			if got := strings.Contains(calls, "tar -xf "); got != c.unpacked {
				t.Errorf("tarball unpacked = %v, want %v\ncalls:\n%s", got, c.unpacked, calls)
			}
			if c.unpacked && !strings.Contains(calls, "--no-same-owner") {
				t.Error("tar keeps the tarball's owners, so agent could own Node.js files")
			}
		})
	}
}

func TestBrowserInstallScript(t *testing.T) {
	v := fixtureValues()
	ud := render(t, v).UserData
	script, owner, perms := writeFile(t, ud, BrowserInstallScript)
	if owner != "root:root" || perms != "'0755'" {
		t.Errorf("owner %q perms %q", owner, perms)
	}
	sc := commands(script)
	for _, want := range []string{
		"zipurl='" + v.Chromium.URL + "'",
		"zipwant='" + v.Chromium.SHA256 + "'",
		"mcpurl='" + v.ChromeDevtoolsMCP.URL + "'",
		"mcpwant='" + v.ChromeDevtoolsMCP.SHA256 + "'",
		`check "$stage/chromium.zip" "$zipwant"`,
		`check "$stage/chrome-devtools-mcp.tgz" "$mcpwant"`,
		"mv /opt/aviary-browser/chrome-linux-arm64 /opt/aviary-browser/chromium",
		"install -d -o browser -g browser -m 0700 /var/lib/aviary-browser",
	} {
		indexOf(t, sc, want)
	}
	// Each SHA-256 is checked before its download is unpacked or installed.
	unzip := indexOf(t, sc, `unzip -q "$stage/chromium.zip" -d /opt/aviary-browser`)
	if indexOf(t, sc, `check "$stage/chromium.zip" "$zipwant"`) > unzip {
		t.Error("unzip runs before the SHA-256 check")
	}
	npm := indexOf(t, sc, `npm install -g --ignore-scripts "$stage/chrome-devtools-mcp.tgz"`)
	if indexOf(t, sc, `check "$stage/chrome-devtools-mcp.tgz" "$mcpwant"`) > npm {
		t.Error("npm install runs before the SHA-256 check")
	}
	// The MCP server is on the agent's PATH, linked after it is installed.
	link := indexOf(t, sc, "ln -sf /opt/nodejs/bin/chrome-devtools-mcp /usr/local/bin/chrome-devtools-mcp")
	if link < npm || indexOf(t, sc, "test -x /usr/local/bin/chrome-devtools-mcp") < link {
		t.Error("chrome-devtools-mcp is not linked into /usr/local/bin after its install")
	}
	for _, want := range []string{"--uid 1001", "--gid browser", "--groups agent", "/usr/sbin/nologin", "--home-dir /var/lib/aviary-browser"} {
		if !strings.Contains(script, want) {
			t.Errorf("useradd lacks %q", want)
		}
	}
	if !strings.Contains(script, "certutil -d sql:/var/lib/aviary-browser/.pki/nssdb -N --empty-password") ||
		!strings.Contains(script, "runuser -u browser") {
		t.Error("the NSS database is not made as user browser")
	}
	// The NSS database exists after the user and folder and is the last step.
	if !strings.HasPrefix(sc[len(sc)-1], "certutil") {
		t.Errorf("last command %q", sc[len(sc)-1])
	}
	prof, o, p := writeFile(t, ud, "/etc/apparmor.d/aviary-chrome")
	if o != "root:root" || p != "'0644'" {
		t.Errorf("profile owner %q perms %q", o, p)
	}
	for _, want := range []string{"userns,", "profile aviary-chrome /opt/aviary-browser/chromium/chrome "} {
		if !strings.Contains(prof, want) {
			t.Errorf("profile lacks %q", want)
		}
	}
	pol, o, p := writeFile(t, ud, "/etc/opt/chrome_for_testing/policies/managed/aviary.json")
	if o != "root:root" || p != "'0644'" || !strings.Contains(pol, `"EncryptedClientHelloEnabled": false`) {
		t.Errorf("policy %q owner %q perms %q", pol, o, p)
	}
	build, _, _ := writeFile(t, ud, BaseBuildScript)
	for _, lib := range []string{"libnss3-tools", "libgbm1", "libasound2t64", "fonts-liberation"} {
		if !strings.Contains(build, lib) {
			t.Errorf("apt list lacks %s", lib)
		}
	}
	for _, bad := range []string{"--remote-debugging-port", "--no-sandbox"} {
		if bytes.Contains(ud, []byte(bad)) {
			t.Errorf("user data holds %q", bad)
		}
	}
}

// codexValues are fixture values of a Codex seed. The Claude Code pin is left out on purpose:
// a Codex seed does not need it.
func codexValues() Values {
	v := fixtureValues()
	v.Agent = AgentCodex
	v.ClaudeCode = ClaudeCode{}
	v.Codex = AgentPin{
		Version:    "0.0.3",
		URL:        "https://codex-fixture.example/rust-v0.0.3/codex-fixture-member.tar.gz",
		SHA256:     strings.Repeat("ef", 32),
		Member:     "codex-fixture-member",
		BinaryPath: CodexBinaryPath,
		Host: AgentFile{
			URL:        "https://codex-fixture.example/rust-v0.0.3/codex-fixture-host.tar.gz",
			SHA256:     strings.Repeat("ab", 32),
			Member:     "codex-fixture-host",
			BinaryPath: CodexHostBinaryPath,
		},
	}
	return v
}

func TestCodexGolden(t *testing.T) {
	got := render(t, codexValues()).UserData
	p := filepath.Join("testdata", "user-data-codex.golden")
	if *update {
		if err := os.WriteFile(p, got, 0o644); err != nil {
			t.Fatal(err)
		}
		return
	}
	want, err := os.ReadFile(p)
	if err != nil {
		t.Fatalf("read %s (run go test -update to write it): %v", p, err)
	}
	if !bytes.Equal(got, want) {
		t.Errorf("%s differs from the rendered output; run go test -update and review the diff", p)
	}
}

// TestCodexSeedHoldsOnlyCodex checks that a Codex seed writes the Codex install script and no
// file of Claude Code, and that the rest of the seed is the same as a Claude Code seed.
func TestCodexSeedHoldsOnlyCodex(t *testing.T) {
	v := codexValues()
	ud := render(t, v).UserData
	script, owner, perms := writeFile(t, ud, CodexInstallScript)
	if owner != "root:root" || perms != "'0755'" {
		t.Errorf("owner %s mode %s", owner, perms)
	}
	for _, s := range []string{"claude", "Claude", "CLAUDE"} {
		if bytes.Contains(ud, []byte(s)) {
			t.Errorf("a Codex seed holds %q", s)
		}
	}
	build, _, _ := writeFile(t, ud, BaseBuildScript)
	for _, l := range commands(build) {
		if strings.HasPrefix(l, CodexInstallScript) {
			t.Error("cloud-init runs the agent install before the guest has the build CA")
		}
	}
	claude := render(t, fixtureValues()).UserData
	cb, _, _ := writeFile(t, claude, BaseBuildScript)
	if cb != build {
		t.Error("the base build script differs between the agents")
	}
	for _, path := range []string{NodeInstallScript, "/etc/aviary/image.json", "/etc/systemd/system/aviary-guest.service"} {
		a, _, _ := writeFile(t, claude, path)
		b, _, _ := writeFile(t, ud, path)
		if a != b {
			t.Errorf("%s differs between the agents", path)
		}
	}
	if bytes.Contains(claude, []byte(CodexInstallScript)) {
		t.Error("a Claude Code seed holds the Codex install script")
	}

	sc := commands(script)
	for _, want := range []string{
		"pinned='0.0.3'",
		"fetch '" + v.Codex.URL + "' '" + v.Codex.SHA256 + "' '" + v.Codex.Member + "'",
		"fetch '" + v.Codex.Host.URL + "' '" + v.Codex.Host.SHA256 + "' '" + v.Codex.Host.Member + "'",
		`install -o root -g root -m 0755 "$stage/out/"'` + v.Codex.Member + "' '" + CodexBinaryPath + "'",
		`install -o root -g root -m 0755 "$stage/out/"'` + v.Codex.Host.Member + "' '" + CodexHostBinaryPath + "'",
	} {
		indexOf(t, sc, want)
	}
	// The SHA-256 is compared before tar first reads the tarball.
	compare := indexOf(t, sc, `if [ "$got" != "$want" ]; then`)
	for i, l := range sc {
		if strings.Contains(l, "tar ") && i < compare {
			t.Errorf("tar runs before the SHA-256 check: %q", l)
		}
	}
	// The single-member check and the regular-file check come before the extraction.
	extract := indexOf(t, sc, `tar -xzf "$stage/$member.tar.gz" -C "$stage/out" --no-same-owner "$member"`)
	for _, want := range []string{`if [ "$names" != "$member" ]; then`, `case "$entry" in`} {
		if i := indexOf(t, sc, want); i < compare || i > extract {
			t.Errorf("%q is not between the SHA-256 check and the extraction", want)
		}
	}
}

func TestCodexValuesAreChecked(t *testing.T) {
	unset := map[string]func(*Values){
		"Codex.Version":    func(v *Values) { v.Codex.Version = "" },
		"Codex.URL":        func(v *Values) { v.Codex.URL = "" },
		"Codex.SHA256":     func(v *Values) { v.Codex.SHA256 = "" },
		"Codex.Member":     func(v *Values) { v.Codex.Member = "" },
		"Codex.BinaryPath": func(v *Values) { v.Codex.BinaryPath = "" },
		"Agent":            func(v *Values) { v.Agent = "" },

		"Codex.Host.URL":        func(v *Values) { v.Codex.Host.URL = "" },
		"Codex.Host.SHA256":     func(v *Values) { v.Codex.Host.SHA256 = "" },
		"Codex.Host.Member":     func(v *Values) { v.Codex.Host.Member = "" },
		"Codex.Host.BinaryPath": func(v *Values) { v.Codex.Host.BinaryPath = "" },
	}
	for field, change := range unset {
		t.Run("unset "+field, func(t *testing.T) {
			v := codexValues()
			change(&v)
			_, err := Render(os.DirFS(templatesDir), v)
			if err == nil || !strings.Contains(err.Error(), field+" is not set") {
				t.Errorf("err = %v", err)
			}
		})
	}
	bad := map[string]func(*Values){
		"unknown agent":     func(v *Values) { v.Agent = "droid" },
		"tarball over http": func(v *Values) { v.Codex.URL = strings.Replace(v.Codex.URL, "https", "http", 1) },
		"tarball of another version": func(v *Values) {
			v.Codex.URL = "https://codex-fixture.example/rust-v0.0.4/codex-fixture-member.tar.gz"
		},
		"tarball of another member": func(v *Values) {
			v.Codex.URL = "https://codex-fixture.example/rust-v0.0.3/codex-other.tar.gz"
		},
		"tarball with a query": func(v *Values) { v.Codex.URL += "?x=1" },
		"tarball with a quote": func(v *Values) {
			v.Codex.URL = "https://codex-fixture.example/r'ust-v0.0.3/codex-fixture-member.tar.gz"
		},
		"member with a slash":      func(v *Values) { v.Codex.Member = "../codex" },
		"member with a dash first": func(v *Values) { v.Codex.Member = "-codex" },
		"member with a space":      func(v *Values) { v.Codex.Member = "codex x" },
		"upper case SHA-256":       func(v *Values) { v.Codex.SHA256 = strings.Repeat("EF", 32) },
		"Codex latest":             func(v *Values) { v.Codex.Version = "latest" },
		"another binary path":      func(v *Values) { v.Codex.BinaryPath = "/usr/bin/codex" },
		"host of another version": func(v *Values) {
			v.Codex.Host.URL = strings.Replace(v.Codex.Host.URL, "v0.0.3", "v0.0.4", 1)
		},
		"host over http":             func(v *Values) { v.Codex.Host.URL = strings.Replace(v.Codex.Host.URL, "https", "http", 1) },
		"host with a slash":          func(v *Values) { v.Codex.Host.Member = "../host" },
		"host with a short SHA-256":  func(v *Values) { v.Codex.Host.SHA256 = "ab" },
		"host with another location": func(v *Values) { v.Codex.Host.BinaryPath = "/home/agent/codex-code-mode-host" },
	}
	for name, change := range bad {
		t.Run(name, func(t *testing.T) {
			v := codexValues()
			change(&v)
			if _, err := Render(os.DirFS(templatesDir), v); err == nil {
				t.Error("Render accepted the value")
			}
		})
	}
}

// codexTarball writes a gzip tarball made by the system tar from the entries that populate
// makes in a fresh folder.
func codexTarball(t *testing.T, populate func(dir string) []string) string {
	t.Helper()
	dir := t.TempDir()
	names := populate(dir)
	out := filepath.Join(t.TempDir(), "codex.tar.gz")
	cmd := exec.Command("/usr/bin/tar", append([]string{"-czf", out, "-C", dir}, names...)...)
	cmd.Env = []string{"PATH=/usr/bin:/bin", "COPYFILE_DISABLE=1"}
	if b, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("tar: %v\n%s", err, b)
	}
	return out
}

// TestCodexInstallScript runs the rendered script on the Mac with the system tar and stubs for
// curl and install. A tarball that is not exactly one regular file with the pinned name is
// refused before anything is installed. Each case runs for the tarball of codex and for that of
// codex-code-mode-host, while the other one is good.
func TestCodexInstallScript(t *testing.T) {
	for _, member := range []string{"codex-fixture-member", "codex-fixture-host"} {
		t.Run(member, func(t *testing.T) { testCodexInstallScript(t, member) })
	}
}

func testCodexInstallScript(t *testing.T, member string) {
	host := member == codexValues().Codex.Host.Member
	file := func(dir, name, body string) {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	cases := []struct {
		name    string
		entries func(dir string) []string
		badSHA  bool
		arg     []string
		wantOK  bool
		tarRuns bool
	}{
		{"one regular member", func(d string) []string { file(d, member, "codex\n"); return []string{member} }, false, []string{"0.0.3"}, true, true},
		{"SHA-256 differs", func(d string) []string { file(d, member, "codex\n"); return []string{member} }, true, []string{"0.0.3"}, false, false},
		{"another version", func(d string) []string { file(d, member, "codex\n"); return []string{member} }, false, []string{"0.0.4"}, false, false},
		{"no version", func(d string) []string { file(d, member, "codex\n"); return []string{member} }, false, nil, false, false},
		{"a second member", func(d string) []string {
			file(d, member, "codex\n")
			file(d, "extra", "x\n")
			return []string{member, "extra"}
		}, false, []string{"0.0.3"}, false, true},
		{"another name", func(d string) []string { file(d, "codex", "codex\n"); return []string{"codex"} }, false, []string{"0.0.3"}, false, true},
		{"the member as a symbolic link", func(d string) []string {
			if err := os.Symlink("/etc/passwd", filepath.Join(d, member)); err != nil {
				t.Fatal(err)
			}
			return []string{member}
		}, false, []string{"0.0.3"}, false, true},
		{"the member as a folder", func(d string) []string {
			if err := os.Mkdir(filepath.Join(d, member), 0o755); err != nil {
				t.Fatal(err)
			}
			return []string{member}
		}, false, []string{"0.0.3"}, false, true},
		{"the member in a folder", func(d string) []string {
			if err := os.Mkdir(filepath.Join(d, "x"), 0o755); err != nil {
				t.Fatal(err)
			}
			file(d, "x/"+member, "codex\n")
			return []string{"x/" + member}
		}, false, []string{"0.0.3"}, false, true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			v := codexValues()
			other := v.Codex.Host.Member
			if host {
				other = v.Codex.Member
			}
			good := codexTarball(t, func(d string) []string { file(d, other, "other\n"); return []string{other} })
			main, second := codexTarball(t, c.entries), good
			if host {
				main, second = second, main
			}
			// The stub for curl takes the second file for the address of the host.
			tarball := filepath.Join(t.TempDir(), "download")
			sums := map[string]string{}
			for from, to := range map[string]string{main: tarball, second: tarball + ".host"} {
				b, err := os.ReadFile(from)
				if err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(to, b, 0o600); err != nil {
					t.Fatal(err)
				}
				sums[to] = sha256Hex(b)
			}
			v.Codex.SHA256, v.Codex.Host.SHA256 = sums[tarball], sums[tarball+".host"]
			if c.badSHA && host {
				v.Codex.Host.SHA256 = sha256Hex([]byte("another tarball"))
			} else if c.badSHA {
				v.Codex.SHA256 = sha256Hex([]byte("another tarball"))
			}
			script, _, _ := writeFile(t, render(t, v).UserData, CodexInstallScript)
			dir, log := stubs(t, map[string]string{
				"curl": strings.Replace(curlStub, `cp "$STUB_DOWNLOAD"`,
					`case "$url" in *fixture-host*) STUB_DOWNLOAD=$STUB_DOWNLOAD.host ;; esac`+"\n"+`cp "$STUB_DOWNLOAD"`, 1),
				"tar": `echo "tar $*" >> "$STUB_LOG"` + "\nexec /usr/bin/tar \"$@\"\n",
			})
			out, err := runScript(t, script, dir, log, tarball, c.arg...)
			if (err == nil) != c.wantOK {
				t.Fatalf("exit error = %v, want success %v\n%s", err, c.wantOK, out)
			}
			calls := readLog(t, log)
			if got := strings.Contains(calls, "install -o root -g root -m 0755 "); got != c.wantOK {
				t.Errorf("binary installed = %v, want %v\ncalls:\n%s", got, c.wantOK, calls)
			}
			if got := strings.Contains(calls, "tar "); got != (c.tarRuns || host && c.badSHA) {
				t.Errorf("tar ran = %v, want %v\ncalls:\n%s", got, c.tarRuns, calls)
			}
			if got := strings.Contains(calls, "-xzf") && strings.Contains(calls, "--no-same-owner "+member+"\n"); got != c.wantOK {
				t.Errorf("tarball extracted = %v, want %v\ncalls:\n%s", got, c.wantOK, calls)
			}
			if c.wantOK {
				for _, want := range []string{
					"curl " + v.Codex.URL,
					"curl " + v.Codex.Host.URL,
					"/out/" + v.Codex.Member + " " + CodexBinaryPath,
					"/out/" + v.Codex.Host.Member + " " + CodexHostBinaryPath,
				} {
					if !strings.Contains(calls, want+"\n") {
						t.Errorf("no call ends in %q\ncalls:\n%s", want, calls)
					}
				}
			}
		})
	}
}

// brokenCurl fails the first $failures calls with the curl exit code and HTTP status given, and
// leaves half a file behind, as a cut transfer does. Then it acts as curlStub.
func brokenCurl(failures, exit int, status string) string {
	return fmt.Sprintf(`printf x >> "$STUB_LOG.tries"
if [ "$(wc -c < "$STUB_LOG.tries")" -le %d ]; then
  while [ "$#" -gt 0 ]; do
    if [ "$1" = --output ]; then printf half > "$2"; fi
    url=$1
    shift
  done
  echo "curl $url" >> "$STUB_LOG"
  printf '%s'
  exit %d
fi
`, failures, status, exit) + curlStub
}

// installScripts returns the four install scripts, each with one download pinned to content.
func installScripts(t *testing.T, content []byte) map[string]string {
	t.Helper()
	v := fixtureValues()
	v.Node.SHA256 = sha256Hex(content)
	v.ClaudeCode.BinarySHA256 = sha256Hex(content)
	v.Chromium.SHA256 = sha256Hex(content)
	seed := render(t, v).UserData
	out := map[string]string{}
	for _, path := range []string{NodeInstallScript, BrowserInstallScript, ClaudeInstallScript} {
		out[path], _, _ = writeFile(t, seed, path)
	}
	out[CodexInstallScript], _, _ = writeFile(t, render(t, codexValues()).UserData, CodexInstallScript)
	return out
}

// TestBrokenDownloadIsTriedAgain is work plan T.6: a broken transfer is tried again a few times,
// an answer of the server that is final is not, and neither is a file with a wrong SHA-256.
func TestBrokenDownloadIsTriedAgain(t *testing.T) {
	content := []byte("fixture binary\n")
	binary := filepath.Join(t.TempDir(), "claude")
	if err := os.WriteFile(binary, content, 0o644); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name     string
		failures int
		exit     int
		status   string
		tries    int
		wantOK   bool
	}{
		{"cut transfer", 1, 18, "200", 2, true},
		{"connection reset three times", 3, 56, "000", 4, true},
		{"timeout", 1, 28, "000", 2, true},
		{"server busy", 1, 22, "503", 2, true},
		{"always cut", 99, 18, "200", 4, false},
		{"not found", 1, 22, "404", 1, false},
		{"forbidden", 1, 22, "403", 1, false},
		{"certificate not trusted", 1, 60, "000", 1, false},
		{"disk full", 1, 23, "200", 1, false},
	}
	script := installScripts(t, content)[ClaudeInstallScript]
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			dir, log := stubs(t, map[string]string{
				"curl": brokenCurl(c.failures, c.exit, c.status), "sleep": "exit 0\n",
			})
			out, err := runScript(t, script, dir, log, binary, "0.0.1")
			if (err == nil) != c.wantOK {
				t.Fatalf("exit error = %v, want success %v\n%s", err, c.wantOK, out)
			}
			calls := readLog(t, log)
			if got := strings.Count(calls, "curl "); got != c.tries {
				t.Errorf("downloads = %d, want %d\n%s", got, c.tries, out)
			}
			if got := strings.Contains(calls, "install "); got != c.wantOK {
				t.Errorf("installed = %v, want %v", got, c.wantOK)
			}
		})
	}
	t.Run("a wrong SHA-256 is final", func(t *testing.T) {
		wrong := installScripts(t, []byte("another binary"))[ClaudeInstallScript]
		dir, log := stubs(t, map[string]string{"curl": curlStub, "sleep": "exit 0\n"})
		if out, err := runScript(t, wrong, dir, log, binary, "0.0.1"); err == nil {
			t.Fatalf("a wrong SHA-256 passed\n%s", out)
		}
		calls := readLog(t, log)
		if strings.Count(calls, "curl ") != 1 || strings.Contains(calls, "install ") {
			t.Errorf("calls:\n%s", calls)
		}
	})
	t.Run("no try starts after the time limit", func(t *testing.T) {
		// Each download takes the whole time. A clock would make this depend on the load of the machine.
		spent := `$({ cat "$STUB_LOG" 2>/dev/null | grep -c '^curl '; } || true) * 1500`
		short := strings.ReplaceAll(script, "$((limit - SECONDS))", "$((limit - "+spent+"))")
		if short == script {
			t.Fatal("the script has no time limit")
		}
		dir, log := stubs(t, map[string]string{
			"curl": brokenCurl(99, 18, "200"), "sleep": "exit 0\n",
		})
		if out, err := runScript(t, short, dir, log, binary, "0.0.1"); err == nil {
			t.Fatalf("passed\n%s", out)
		}
		if got := strings.Count(readLog(t, log), "curl "); got != 1 {
			t.Errorf("downloads = %d, want 1", got)
		}
	})
}

// TestEveryInstallScriptTriesABrokenDownloadAgain runs the four scripts with one cut transfer.
func TestEveryInstallScriptTriesABrokenDownloadAgain(t *testing.T) {
	content := []byte("fixture\n")
	file := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(file, content, 0o644); err != nil {
		t.Fatal(err)
	}
	for path, script := range installScripts(t, content) {
		t.Run(filepath.Base(path), func(t *testing.T) {
			dir, log := stubs(t, map[string]string{
				"curl": brokenCurl(1, 18, "200"), "sleep": "exit 0\n",
			})
			var args []string
			switch path {
			case ClaudeInstallScript:
				args = []string{"0.0.1"}
			case CodexInstallScript:
				args = []string{codexValues().Codex.Version}
			}
			// Later steps of a script may fail on the stubs; only the first download counts here.
			out, _ := runScript(t, script, dir, log, file, args...)
			first := ""
			for _, call := range strings.Split(readLog(t, log), "\n") {
				if !strings.HasPrefix(call, "curl ") {
					continue
				}
				if first == call {
					return
				}
				first = call
			}
			t.Errorf("the cut download was not tried again\n%s", out)
		})
	}
}
