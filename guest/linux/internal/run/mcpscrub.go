package run

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"time"
)

// The mcpOAuth scrub. Claude Desktop connected to a run
// writes the tokens of the MCP servers into the agent's credentials file. They
// are the person's, so the guest empties every access and refresh token under
// `mcpOAuth` and leaves every other key as it is (the Claude sign-in stays).
// No value is ever logged.

// CredentialsFile is the agent's credentials file, relative to its home.
const CredentialsFile = ".claude/.credentials.json"

// maxCredentialsBytes bounds what the root process reads from a file the agent
// controls.
const maxCredentialsBytes = 1 << 20

// scrubMCPOAuth rewrites the credentials file below home when it holds a
// token under mcpOAuth. The file is reached through os.Root, so a link cannot
// lead outside the home; a link, or anything that is not a regular file, is
// left alone. The new file is made beside it, with mode 0600 and the owner
// uid and gid, and renamed over it. It reports whether it rewrote the file.
func scrubMCPOAuth(home string, uid, gid int) (bool, error) {
	root, err := os.OpenRoot(home)
	if err != nil {
		return false, err
	}
	defer func() { _ = root.Close() }() // read-side handle; nothing to flush
	st, err := root.Lstat(CredentialsFile)
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if !st.Mode().IsRegular() {
		return false, errors.New("the credentials file is not a regular file")
	}
	if st.Size() > maxCredentialsBytes {
		return false, errors.New("the credentials file is too large")
	}
	rf, err := root.Open(CredentialsFile)
	if err != nil {
		return false, err
	}
	data, err := io.ReadAll(io.LimitReader(rf, maxCredentialsBytes+1))
	_ = rf.Close()
	if err != nil {
		return false, err
	}
	if len(data) > maxCredentialsBytes {
		return false, errors.New("the credentials file is too large")
	}
	out, changed, err := emptyMCPTokens(data)
	if err != nil || !changed {
		return false, err
	}
	tmp := CredentialsFile + ".aviary-tmp"
	_ = root.Remove(tmp)
	f, err := root.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return false, err
	}
	fail := func(err error) (bool, error) {
		_ = f.Close()
		_ = root.Remove(tmp)
		return false, err
	}
	if _, err := f.Write(out); err != nil {
		return fail(err)
	}
	if err := f.Chmod(0o600); err != nil {
		return fail(err)
	}
	if err := f.Chown(uid, gid); err != nil {
		return fail(err)
	}
	if err := f.Close(); err != nil {
		_ = root.Remove(tmp)
		return false, err
	}
	if err := root.Rename(tmp, CredentialsFile); err != nil {
		_ = root.Remove(tmp)
		return false, err
	}
	return true, nil
}

// emptyMCPTokens empties accessToken and refreshToken of every entry of the
// top-level mcpOAuth object. It reports whether anything changed; the other
// keys are kept, in their own order. A file that is not a JSON object, or has
// no mcpOAuth object, is left as it is.
func emptyMCPTokens(data []byte) ([]byte, bool, error) {
	var top map[string]json.RawMessage
	if err := json.Unmarshal(data, &top); err != nil {
		return nil, false, errors.New("the credentials file is not a JSON object")
	}
	raw, ok := top["mcpOAuth"]
	if !ok {
		return nil, false, nil
	}
	var servers map[string]json.RawMessage
	if err := json.Unmarshal(raw, &servers); err != nil {
		return nil, false, nil
	}
	changed := false
	for name, sraw := range servers {
		var server map[string]json.RawMessage
		if err := json.Unmarshal(sraw, &server); err != nil {
			continue
		}
		for _, key := range []string{"accessToken", "refreshToken"} {
			v, ok := server[key]
			if !ok || bytes.Equal(bytes.TrimSpace(v), []byte(`""`)) {
				continue
			}
			server[key] = json.RawMessage(`""`)
			changed = true
		}
		b, err := json.Marshal(server)
		if err != nil {
			return nil, false, err
		}
		servers[name] = b
	}
	if !changed {
		return nil, false, nil
	}
	b, err := json.Marshal(servers)
	if err != nil {
		return nil, false, err
	}
	top["mcpOAuth"] = b
	out, err := json.Marshal(top)
	if err != nil {
		return nil, false, err
	}
	return out, true, nil
}

// watchMCPOAuth scrubs the file at once, on every change of its folder where
// the system tells (inotify, mcpwatch_linux.go), and every interval as a
// fallback, until ctx ends. A token Desktop writes is emptied within moments,
// not at the next pass. It logs one line when it rewrote the file, never a
// value.
func watchMCPOAuth(ctx context.Context, home string, uid, gid int, interval time.Duration, log func(string, ...any)) {
	if interval <= 0 {
		interval = DefaultScanInterval
	}
	once := func() {
		changed, err := scrubMCPOAuth(home, uid, gid)
		switch {
		case err != nil:
			log("mcpOAuth scrub: %v", err)
		case changed:
			log("mcpOAuth scrub: emptied the MCP tokens in %s", CredentialsFile)
		}
	}
	events := make(chan struct{}, 1)
	watching := false
	attach := func() {
		if !watching {
			watching = watchCredentialsFolder(ctx, filepath.Join(home, filepath.Dir(CredentialsFile)), events)
		}
	}
	attach()
	once()
	retry := time.Second
	if retry > interval {
		retry = interval
	}
	t := time.NewTicker(retry)
	defer t.Stop()
	last := time.Now()
	for {
		select {
		case <-ctx.Done():
			return
		case <-events:
			once()
			last = time.Now()
		case <-t.C:
			attach()
			if !watching || time.Since(last) >= interval {
				once()
				last = time.Now()
			}
		}
	}
}
