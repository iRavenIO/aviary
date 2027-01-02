package client

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// KnownHost asks the ssh-keygen of this machine what the person's own list of servers says about a name. A name that nobody
// wrote down there is unknown, and so is one with keys of other kinds only.
func KnownHost(ctx context.Context, host string, key []byte) HostKnown {
	if strings.HasPrefix(host, "-") {
		return HostUnknown
	}
	ctx, stop := context.WithTimeout(ctx, 10*time.Second)
	defer stop()
	out, _ := exec.CommandContext(ctx, "ssh-keygen", "-F", host).Output() // it ends with 1 when there is none
	var all []byte
	if home, err := os.UserHomeDir(); err == nil {
		all, _ = os.ReadFile(filepath.Join(home, ".ssh", "known_hosts")) // no list is a list without a name
	}
	return knownIn(string(out), string(all), key)
}

// knownIn judges by the lines about the name, and by the whole list. A place can give any name to a server, so a key that the list
// has under another name is told: the sign-in could be for that one.
func knownIn(named, all string, key []byte) HostKnown {
	found := HostUnknown
	text := base64.StdEncoding.EncodeToString(key)
	for line := range strings.Lines(all + "\n" + named) {
		words := strings.Fields(line)
		if len(words) > 0 && strings.HasPrefix(words[0], "#") || !slices.Contains(words, text) {
			continue
		}
		if words[0] == "@revoked" {
			return HostOther
		}
		found = HostElsewhere
	}
	for line := range strings.Lines(named) {
		words := strings.Fields(line)
		if len(words) < 3 || strings.HasPrefix(words[0], "#") || strings.HasPrefix(words[0], "@") {
			continue
		}
		one, err := base64.StdEncoding.DecodeString(words[2])
		switch {
		case err != nil:
		case bytes.Equal(one, key):
			return HostSame
		case words[1] == keyKind(key):
			found = HostOther
		}
	}
	return found
}

func keyKind(key []byte) string {
	if len(key) < 4 {
		return ""
	}
	n := binary.BigEndian.Uint32(key)
	if uint64(n) > uint64(len(key)-4) {
		return ""
	}
	return string(key[4 : 4+n])
}

// PublicKey reads the first key out of the text of a public key file, as ssh-keygen writes it.
func PublicKey(text string) (key []byte, good bool) {
	words := strings.Fields(text)
	if len(words) < 2 {
		return nil, false
	}
	key, err := base64.StdEncoding.DecodeString(words[1])
	return key, err == nil && words[0] != "" && keyKind(key) == words[0]
}
