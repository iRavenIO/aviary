package seed

import (
	"strings"
	"testing"
)

// The container packages of spike SK-1, from the Ubuntu archive.
var containerPackages = []string{
	"podman", "podman-docker", "uidmap", "slirp4netns", "fuse-overlayfs", "docker-compose-v2",
}

const (
	mirrorConf  = "/etc/containers/registries.conf.d/50-aviary-mirror.conf"
	agentEnv    = "/etc/profile.d/aviary-containers.sh"
	lingerFile  = "/var/lib/systemd/linger/agent"
	socketWants = "/home/agent/.config/systemd/user/sockets.target.wants/podman.socket"
)

func renderedAgents(t *testing.T) map[string][]byte {
	t.Helper()
	return map[string][]byte{
		"claude-code": render(t, fixtureValues()).UserData,
		"codex":       render(t, codexValues()).UserData,
	}
}

func baseBuildCommands(t *testing.T, ud []byte) []string {
	t.Helper()
	build, _, _ := writeFile(t, ud, BaseBuildScript)
	return commands(build)
}

func TestContainerPackagesAreInstalled(t *testing.T) {
	for agent, ud := range renderedAgents(t) {
		var line string
		for _, c := range baseBuildCommands(t, ud) {
			if strings.HasPrefix(c, "apt-get install ") {
				line = c
			}
		}
		fields := strings.Fields(line)
		for _, p := range containerPackages {
			found := false
			for _, f := range fields {
				found = found || f == p
			}
			if !found {
				t.Errorf("%s: apt-get install does not install %s", agent, p)
			}
		}
	}
}

func TestMirrorConfiguration(t *testing.T) {
	want := `unqualified-search-registries = ["docker.io"]
[[registry]]
prefix = "docker.io"
location = "docker.io"
[[registry.mirror]]
location = "registry.aviary.internal"
insecure = true
`
	for agent, ud := range renderedAgents(t) {
		content, owner, perms := writeFile(t, ud, mirrorConf)
		if owner != "root:root" || perms != "'0644'" {
			t.Errorf("%s: mirror file owner %s mode %s", agent, owner, perms)
		}
		if content != want {
			t.Errorf("%s: mirror file = %q, want %q", agent, content, want)
		}
	}
}

func TestAgentContainerEnvironment(t *testing.T) {
	for agent, ud := range renderedAgents(t) {
		content, owner, perms := writeFile(t, ud, agentEnv)
		if owner != "root:root" || perms != "'0644'" {
			t.Errorf("%s: environment file owner %s mode %s", agent, owner, perms)
		}
		for _, want := range []string{
			"export XDG_RUNTIME_DIR=/run/user/1000",
			"export DOCKER_HOST=unix:///run/user/1000/podman/podman.sock",
		} {
			if !strings.Contains(content, want) {
				t.Errorf("%s: environment file has no %q", agent, want)
			}
		}
	}
}

func TestRootlessPodmanSetup(t *testing.T) {
	for agent, ud := range renderedAgents(t) {
		cmds := baseBuildCommands(t, ud)
		install := -1
		for i, c := range cmds {
			if strings.HasPrefix(c, "apt-get install ") {
				install = i
			}
		}
		steps := []string{
			"grep -q '^agent:' /etc/subuid",
			"grep -q '^agent:' /etc/subgid",
			"install -o root -g root -m 0644 /dev/null " + lingerFile,
			"test -f /usr/lib/systemd/user/podman.socket",
			"ln -sfn /usr/lib/systemd/user/podman.socket " + socketWants,
			"chown -h agent:agent " + socketWants,
		}
		prev := install
		for _, s := range steps {
			i := indexOf(t, cmds, s)
			if i <= prev {
				t.Errorf("%s: %q is out of order", agent, s)
			}
			prev = i
		}
		// The subordinate ids come from useradd; the build checks them and adds none.
		for _, c := range cmds {
			if strings.Contains(c, "/etc/subuid") && !strings.HasPrefix(c, "grep -q ") ||
				strings.Contains(c, "/etc/subgid") && !strings.HasPrefix(c, "grep -q ") ||
				strings.Contains(c, "usermod") {
				t.Errorf("%s: the build changes the subordinate ids: %q", agent, c)
			}
		}
	}
}

// TestContainersGiveAgentNoRoot checks that the container setup adds no way to root for
// agent: no sudoers change, no group, no setuid file.
func TestContainersGiveAgentNoRoot(t *testing.T) {
	for agent, ud := range renderedAgents(t) {
		text := string(ud)
		for _, bad := range []string{
			"sudoers", "NOPASSWD", "usermod", "gpasswd", "adduser", "chmod u+s", "chmod 4",
			"groups:", "sudo:",
		} {
			if strings.Contains(text, bad) {
				t.Errorf("%s: user-data holds %q", agent, bad)
			}
		}
	}
}
