package clean

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"path"
	"slices"
	"strings"
	"syscall"
)

// The session check of an image session (premium plan E, section 1.11). It
// runs after Clean, before the seal, and reads names and the account files
// only: a credential file is found by its path, its content is never read.

// AgentUser is the user runs use. A session's root shell must not leave it
// with root rights.
const AgentUser = "agent"

// credentialNames are looked for in every home, by path only.
var credentialNames = []string{
	".npmrc", ".git-credentials", ".aws/credentials", ".config/gh/hosts.yml",
	".docker/config.json", ".netrc", ".pypirc", ".claude/.credentials.json",
	".codex/auth.json",
}

// sshKeyPrefix names the private keys in a home's .ssh folder.
const sshKeyPrefix = "id_"

// adminGroups give sudo rights on Debian and Ubuntu (sudo, admin) and on other
// systems (wheel).
var adminGroups = []string{"sudo", "admin", "wheel"}

// The account files the check reads.
const (
	passwdPath   = "/etc/passwd"
	groupPath    = "/etc/group"
	sudoersPath  = "/etc/sudoers"
	sudoersDPath = "/etc/sudoers.d"
)

// SessionFindings is what the session check found.
type SessionFindings struct {
	// FoundFiles are the credential files found, as paths in the guest, in
	// name order.
	FoundFiles []string
	// PrivilegeFault says why the agent user has root rights; "" means none.
	PrivilegeFault string
}

// CheckSession looks for credential files in /root and every home in /home,
// and for root rights of AgentUser. An account file that exists but cannot be
// read is an error: the check never passes on what it could not see.
func (c *Cleaner) CheckSession() (SessionFindings, error) {
	var out SessionFindings
	found, err := c.credentialFiles()
	if err != nil {
		return out, err
	}
	out.FoundFiles = found
	fault, err := c.privilegeFault()
	if err != nil {
		return out, err
	}
	out.PrivilegeFault = fault
	return out, nil
}

// credentialFiles lists the credential files by Lstat: a link counts as found
// and is not followed.
func (c *Cleaner) credentialFiles() ([]string, error) {
	var found []string
	var errs []error
	exists := func(guestPath string) {
		_, err := os.Lstat(c.abs(guestPath))
		switch {
		case err == nil:
			found = append(found, guestPath)
		case !errors.Is(err, os.ErrNotExist) && !isNotDir(err):
			errs = append(errs, err)
		}
	}
	for _, home := range c.homes() {
		for _, n := range credentialNames {
			exists(path.Join(home, n))
		}
		ssh := path.Join(home, ".ssh")
		info, err := os.Lstat(c.abs(ssh))
		if err != nil {
			if !errors.Is(err, os.ErrNotExist) && !isNotDir(err) {
				errs = append(errs, err)
			}
			continue
		}
		if !info.IsDir() {
			continue
		}
		entries, err := os.ReadDir(c.abs(ssh))
		if err != nil {
			errs = append(errs, err)
			continue
		}
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), sshKeyPrefix) {
				found = append(found, path.Join(ssh, e.Name()))
			}
		}
	}
	slices.Sort(found)
	return found, errors.Join(errs...)
}

// isNotDir is true for ENOTDIR: a component of the path is a file.
func isNotDir(err error) bool {
	return errors.Is(err, syscall.ENOTDIR)
}

// privilegeFault is the first reason AgentUser has root rights, or "".
func (c *Cleaner) privilegeFault() (string, error) {
	passwd, err := c.readLines(passwdPath)
	if err != nil {
		return "", err
	}
	agentGID := ""
	agentUID := ""
	for _, line := range passwd {
		f := strings.Split(line, ":")
		if len(f) < 4 {
			continue
		}
		if f[2] == "0" && f[0] != "root" {
			return fmt.Sprintf("the user %s has uid 0", f[0]), nil
		}
		if f[0] == AgentUser {
			agentUID, agentGID = f[2], f[3]
		}
	}

	group, err := c.readLines(groupPath)
	if err != nil {
		return "", err
	}
	for _, line := range group {
		f := strings.Split(line, ":")
		if len(f) < 4 || !slices.Contains(adminGroups, f[0]) {
			continue
		}
		if agentGID != "" && f[2] == agentGID {
			return fmt.Sprintf("the group %s is the primary group of %s", f[0], AgentUser), nil
		}
		for _, member := range strings.Split(f[3], ",") {
			if strings.TrimSpace(member) == AgentUser {
				return fmt.Sprintf("%s is in the group %s", AgentUser, f[0]), nil
			}
		}
	}

	files := []string{sudoersPath}
	entries, err := os.ReadDir(c.abs(sudoersDPath))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return "", err
	}
	for _, e := range entries {
		files = append(files, path.Join(sudoersDPath, e.Name()))
	}
	for _, f := range files {
		lines, err := c.readLines(f)
		if err != nil {
			return "", err
		}
		for _, line := range lines {
			if sudoersNamesAgent(line, agentUID, agentGID) {
				return fmt.Sprintf("%s names %s", f, AgentUser), nil
			}
		}
	}
	return "", nil
}

// sudoersNamesAgent is true when a sudoers line names AgentUser, its group
// (by name or gid), its uid, or gives a rule to ALL users. It is wide on purpose: a line it
// cannot tell apart refuses the seal, which the person can fix in the shell.
func sudoersNamesAgent(line, agentUID, agentGID string) bool {
	line = strings.TrimSpace(line)
	// #include and #includedir are directives, not comments; they name files,
	// not users. Any other '#' starts a comment, except "#<uid>" as a user.
	if strings.HasPrefix(line, "#include") || strings.HasPrefix(line, "@include") {
		return false
	}
	if i := commentStart(line); i >= 0 {
		line = line[:i]
	}
	tokens := strings.FieldsFunc(line, func(r rune) bool {
		return r == ' ' || r == '\t' || r == ',' || r == '=' || r == ':' || r == '(' || r == ')' || r == '!'
	})
	if len(tokens) == 0 {
		return false
	}
	if tokens[0] == "ALL" {
		return true
	}
	for _, t := range tokens {
		if t == AgentUser || t == "%"+AgentUser {
			return true
		}
		if (agentUID != "" && t == "#"+agentUID) || (agentGID != "" && t == "%#"+agentGID) {
			return true
		}
	}
	return false
}

// commentStart is the index of a '#' that starts a comment, or -1. A '#'
// followed by a digit is a uid ("#1000"), not a comment.
func commentStart(line string) int {
	for i := 0; i < len(line); i++ {
		if line[i] != '#' {
			continue
		}
		if i+1 < len(line) && line[i+1] >= '0' && line[i+1] <= '9' {
			continue
		}
		return i
	}
	return -1
}

// readLines reads an account file. A missing file has no lines. A link is
// refused: the account files of an image are plain files.
func (c *Cleaner) readLines(guestPath string) ([]string, error) {
	info, err := os.Lstat(c.abs(guestPath))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%s is not a plain file", guestPath)
	}
	file, err := os.Open(c.abs(guestPath))
	if err != nil {
		return nil, err
	}
	defer func() { _ = file.Close() }()
	var lines []string
	s := bufio.NewScanner(file)
	s.Buffer(make([]byte, 64*1024), 1<<20)
	for s.Scan() {
		lines = append(lines, s.Text())
	}
	if err := s.Err(); err != nil {
		return nil, err
	}
	return lines, nil
}
