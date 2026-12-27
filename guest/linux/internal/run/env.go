package run

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// DefaultPath is the PATH of the agent when the host gives none.
const DefaultPath = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

// agentShell is the SHELL of the agent when the host gives none.
const agentShell = "/bin/bash"

// agentEnvironment returns the agent's whole environment: what the host
// gave, plus HOME, USER, LOGNAME, SHELL and PATH, plus TERM when a terminal is
// used. A value the host gave wins over each of these, except the CA trust
// variables, which are set only with an installed CA and always to the system bundle. Nothing comes from the
// guest's own environment.
func agentEnvironment(u proto.GuestUser, given map[string]string, term string, tty, caInstalled bool) map[string]string {
	env := map[string]string{
		"HOME":    u.Home,
		"USER":    u.Name,
		"LOGNAME": u.Name,
		"SHELL":   agentShell,
		"PATH":    DefaultPath,
	}
	if tty {
		env["TERM"] = term
	}
	// Group K: rootless Podman of the image listens on the user's runtime
	// folder; docker and docker compose find it through DOCKER_HOST. Root uses
	// Podman's own system socket, so nothing is set for it. The run's own
	// variables may still replace both.
	if u.UID > 0 {
		runtime := "/run/user/" + strconv.FormatInt(u.UID, 10)
		env["XDG_RUNTIME_DIR"] = runtime
		env["DOCKER_HOST"] = "unix://" + runtime + "/podman/podman.sock"
	}
	for k, v := range given {
		env[k] = v
	}
	if caInstalled {
		applyCATrust(env)
	}
	return env
}

// applySSHAgent points SSH_AUTH_SOCK at the guest's agent socket, over any value the
// image or the person set. An empty path (the socket is off) leaves env as it is.
func applySSHAgent(env map[string]string, socket string) {
	if socket != "" {
		env["SSH_AUTH_SOCK"] = socket
	}
}

// environList turns the map into NAME=value entries in name order.
func environList(env map[string]string) []string {
	out := make([]string, 0, len(env))
	for k, v := range env {
		out = append(out, k+"="+v)
	}
	slices.Sort(out)
	return out
}

// resolveProgram finds the agent's program. A name with a slash is used as it
// is. A bare name is searched in the PATH of the agent's environment, not in
// the guest agent's own.
func resolveProgram(name, path string) (string, error) {
	if strings.Contains(name, "/") {
		return name, nil
	}
	for _, dir := range strings.Split(path, ":") {
		if dir == "" || !filepath.IsAbs(dir) {
			continue
		}
		p := filepath.Join(dir, name)
		if st, err := os.Stat(p); err == nil && st.Mode().IsRegular() && st.Mode().Perm()&0o111 != 0 {
			return p, nil
		}
	}
	return "", fmt.Errorf("%s: not found in PATH", name)
}

// supplementaryGroups returns the groups of a user: the primary group first,
// then every group of the file whose member list holds the name. This is
// initgroups(3) for the files of a simple Linux guest. file is /etc/group.
func supplementaryGroups(file, name string, gid uint32) ([]uint32, error) {
	groups := []uint32{gid}
	f, err := os.Open(file)
	if errors.Is(err, os.ErrNotExist) {
		return groups, nil
	}
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		// name:password:gid:member,member
		fields := strings.Split(sc.Text(), ":")
		if len(fields) < 4 || !slices.Contains(strings.Split(fields[3], ","), name) {
			continue
		}
		n, err := strconv.ParseUint(fields[2], 10, 32)
		if err != nil {
			continue
		}
		if g := uint32(n); !slices.Contains(groups, g) {
			groups = append(groups, g)
		}
	}
	return groups, sc.Err()
}
