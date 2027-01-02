package client

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/iRavenIO/aviary/go/agentdef"
)

// ErrSignInOver says that the sign-in of this machine has run out. The program that owns it renews it when the person uses it.
var ErrSignInOver = errors.New("the sign-in of this machine has run out: open the agent here once, or sign in again")

// AppFolder is where the app keeps the definitions of the agents and the rules for their calls.
const AppFolder = "/Applications/Aviary.app/Contents/Resources"

// SignInWay is a way to sign in that reads what another program of this machine keeps: where the sign-in is, and the only calls that
// may have it.
type SignInWay struct {
	Title          string
	Host           string
	Header, Format string
	// AccountHeader is the field of a call that carries SignIn.Account.
	AccountHeader string
	Calls         []modelCalls

	prefix, keychain, file          string
	tokenPath, endPath, accountPath string
}

type modelCalls struct {
	Host    string   `json:"host"`
	Methods []string `json:"methods"`
	Paths   []string `json:"paths"`
}

var agentName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,62}$`)

// ReadSignInWay finds a way to sign in among the files of the app on this machine. Nothing of it comes from the cluster.
func ReadSignInWay(app, agent, slot, choice string) (SignInWay, error) {
	none := errors.New("this machine has no such sign-in for the agent")
	if !agentName.MatchString(agent) {
		return SignInWay{}, none
	}
	data, err := os.ReadFile(filepath.Join(app, "agents", agent+".json"))
	if err != nil {
		return SignInWay{}, errors.New("the definition of the agent is not in " + app + ": install the app, or name its folder Resources with --app")
	}
	d, err := agentdef.Read(data)
	if err != nil {
		return SignInWay{}, err
	}
	in, way, ok := d.Way(slot, choice)
	if !ok || way.Setup.HostKeychain == "" && way.Setup.HostFile == "" {
		return SignInWay{}, none
	}
	if len(in.Hosts) != 1 || in.Schema == "" || strings.Count(way.Format, "{secret}") != 1 {
		return SignInWay{}, errors.New("the definition of the agent does not say which calls may have the sign-in")
	}
	out := SignInWay{
		Title: way.Title, Host: in.Hosts[0], Header: way.Header, Format: way.Format, prefix: way.Setup.TokenPrefix,
		keychain: way.Setup.HostKeychain, file: way.Setup.HostFile,
		tokenPath: way.Setup.TokenPath, endPath: way.Setup.ExpiresAtPath, accountPath: way.Setup.AccountPath,
	}
	if way.SignInFile != nil {
		form, err := agentdef.ReadSignInFile(filepath.Join(app, "built-in-rules", "sign-in-files.json"), string(way.SignInFile.Form))
		if err != nil {
			return SignInWay{}, err
		}
		out.AccountHeader = form.AccountHeader
	} else if out.accountPath != "" {
		return SignInWay{}, errors.New("the definition of the agent does not say where the account goes")
	}
	if data, err = os.ReadFile(filepath.Join(app, "built-in-rules", "rules.json")); err != nil {
		return SignInWay{}, err
	}
	var table map[string][]modelCalls
	if err := json.Unmarshal(data, &table); err != nil {
		return SignInWay{}, err
	}
	out.Calls = slices.DeleteFunc(table[in.Schema], func(c modelCalls) bool { return c.Host != out.Host || len(c.Methods) == 0 || len(c.Paths) == 0 })
	if len(out.Calls) == 0 {
		return SignInWay{}, errors.New("there is no rule for the calls of this agent")
	}
	return out, nil
}

const mostSignIn = 64 << 10

// Read gives the sign-in as it is now. An error says nothing of what was read.
func (w SignInWay) Read(ctx context.Context) (SignIn, error) {
	var text []byte
	var err error
	if w.keychain != "" {
		text, err = fromKeychain(ctx, w.keychain)
	} else {
		text, err = fromHome(w.file)
	}
	defer clear(text)
	if err != nil {
		return SignIn{}, err
	}
	return w.parse(text, time.Now())
}

func (w SignInWay) parse(text []byte, now time.Time) (SignIn, error) {
	bad := errors.New("the sign-in of this machine has another form than this version knows")
	var all map[string]any
	d := json.NewDecoder(bytes.NewReader(text))
	d.UseNumber()
	if d.Decode(&all) != nil {
		return SignIn{}, bad
	}
	token, _ := at(all, w.tokenPath).(string)
	if len(token) <= len(w.prefix) || !strings.HasPrefix(token, w.prefix) || strings.ContainsFunc(token, func(r rune) bool { return r <= ' ' || r > '~' }) {
		return SignIn{}, bad
	}
	out := SignIn{Token: token}
	if w.accountPath != "" {
		out.Account, _ = at(all, w.accountPath).(string)
		if !accountID.MatchString(out.Account) {
			return SignIn{}, bad
		}
	}
	var end time.Time
	if w.endPath != "" {
		n, _ := at(all, w.endPath).(json.Number)
		ms, err := n.Int64()
		if err != nil {
			return SignIn{}, bad
		}
		end = time.UnixMilli(ms)
	} else {
		var good bool
		if end, good = endOf(token); !good {
			return SignIn{}, bad
		}
	}
	if !end.After(now) {
		return SignIn{}, ErrSignInOver
	}
	return out, nil
}

var accountID = regexp.MustCompile(`^[A-Za-z0-9_-]{1,128}$`)

func at(in map[string]any, path string) any {
	var v any = in
	for _, name := range strings.Split(path, ".") {
		m, _ := v.(map[string]any)
		v = m[name]
	}
	return v
}

// endOf reads the end out of a token that is a JWT. Its signature is for the provider.
func endOf(token string) (time.Time, bool) {
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return time.Time{}, false
	}
	text, err := base64.RawURLEncoding.DecodeString(parts[1])
	var claims struct {
		Exp float64 `json:"exp"`
	}
	if err != nil || json.Unmarshal(text, &claims) != nil || claims.Exp <= 0 || claims.Exp > 1e12 {
		return time.Time{}, false
	}
	return time.Unix(int64(claims.Exp), 0), true
}

// fromKeychain asks the program of macOS for the one item of this person. macOS can ask the person whether it may.
func fromKeychain(ctx context.Context, item string) ([]byte, error) {
	if runtime.GOOS != "darwin" {
		return nil, errors.New("this sign-in is in the keychain of a Mac, and this machine is none")
	}
	who, err := user.Current()
	if err != nil {
		return nil, err
	}
	ctx, stop := context.WithTimeout(ctx, time.Minute)
	defer stop()
	out, err := exec.CommandContext(ctx, "/usr/bin/security", "find-generic-password", "-s", item, "-a", who.Username, "-w").Output()
	if err != nil {
		return nil, errors.New("the keychain gives no sign-in of this name")
	}
	return bytes.TrimSuffix(out, []byte("\n")), nil
}

// fromHome reads a file below the home that belongs to this person and that nobody else can change or read.
func fromHome(name string) ([]byte, error) {
	rest, good := strings.CutPrefix(name, "~/")
	home, err := os.UserHomeDir()
	if !good || err != nil {
		return nil, errors.New("the sign-in file has no good place")
	}
	f, err := os.OpenFile(filepath.Join(home, filepath.FromSlash(rest)), os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, errors.New("there is no sign-in file at " + name)
	}
	defer func() { _ = f.Close() }()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	owner, _ := info.Sys().(*syscall.Stat_t)
	if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 || owner == nil || int(owner.Uid) != os.Getuid() || info.Size() > mostSignIn {
		return nil, errors.New("the sign-in file " + name + " is not for this person alone: give it the mode 600")
	}
	return io.ReadAll(io.LimitReader(f, mostSignIn))
}
