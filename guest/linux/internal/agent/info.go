package agent

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

// Paths the hello reads, as seen in the guest.
const (
	// ImageFile holds {"imageId": "<id>"}, written by the build (spec 14.3,
	// plan ruling Q17).
	ImageFile = "/etc/aviary/image.json"
	// OSReleaseFile names the guest system.
	OSReleaseFile = "/etc/os-release"
	// ProcStatFile holds the boot time as "btime <seconds>".
	ProcStatFile = "/proc/stat"
	// FallbackOS is sent when /etc/os-release has no usable PRETTY_NAME.
	// Spec is silent on the fallback.
	FallbackOS = "Linux"
	// imageFileLimit is the most bytes read from ImageFile.
	imageFileLimit = 4096
)

// hello returns the guest's hello (spec 14.3, amendment B13). NextAnswer is
// set by attachControl, which knows the kept answers.
func (a *Agent) hello() proto.Hello {
	return proto.Hello{
		ProtocolNumber:  proto.ProtocolNumber,
		GuestVersion:    a.cfg.Version,
		OS:              a.osName(),
		BootTime:        a.bootTime(),
		ImageID:         a.imageID(),
		GuestInstanceID: a.instance,
		NextAnswer:      1,
	}
}

// probeHello is a valid hello whose fields a caller replaces one at a time
// to check a value against the protocol's rules.
func probeHello() proto.Hello {
	return proto.Hello{
		ProtocolNumber: proto.ProtocolNumber, GuestVersion: "x", OS: "x",
		GuestInstanceID: "x", NextAnswer: 1,
	}
}

func (a *Agent) path(guestPath string) string {
	return filepath.Join(a.root, filepath.FromSlash(guestPath))
}

// imageID reads the image id. It is information only (spec 14.3): a missing
// or broken file gives "", which proto.Hello allows for a guest without the
// file.
//
// Spec is silent: unknown members of the file are ignored, and an id that
// proto refuses is sent as "" and noted on the console.
func (a *Agent) imageID() string {
	b, err := readLimited(a.path(ImageFile), imageFileLimit)
	if err != nil {
		if !os.IsNotExist(err) {
			a.logf("cannot read %s: %v", ImageFile, err)
		}
		return ""
	}
	var file struct {
		ImageID string `json:"imageId"`
	}
	if err := json.Unmarshal(b, &file); err != nil {
		a.logf("%s is not valid JSON: %v", ImageFile, err)
		return ""
	}
	probe := probeHello()
	probe.ImageID = file.ImageID
	if err := probe.Validate(); err != nil {
		a.logf("%s holds an image id the protocol refuses", ImageFile)
		return ""
	}
	return file.ImageID
}

// osName is PRETTY_NAME of /etc/os-release, or FallbackOS.
func (a *Agent) osName() string {
	b, err := readLimited(a.path(OSReleaseFile), 64*1024)
	if err != nil {
		return FallbackOS
	}
	for _, line := range strings.Split(string(b), "\n") {
		value, ok := strings.CutPrefix(strings.TrimSpace(line), "PRETTY_NAME=")
		if !ok {
			continue
		}
		value = unquote(value)
		probe := probeHello()
		probe.OS = value
		if probe.Validate() != nil {
			return FallbackOS
		}
		return value
	}
	return FallbackOS
}

// unquote removes the shell quotes of an os-release value.
func unquote(v string) string {
	if len(v) < 2 || (v[0] != '"' && v[0] != '\'') || v[len(v)-1] != v[0] {
		return v
	}
	quote := v[0]
	v = v[1 : len(v)-1]
	if quote == '"' {
		v = strings.NewReplacer(`\"`, `"`, `\\`, `\`, `\$`, `$`, "\\`", "`").Replace(v)
	}
	return v
}

// bootTime is the boot time from /proc/stat, in microseconds since the
// epoch. Spec is silent: without that file it is the time the guest agent
// started.
func (a *Agent) bootTime() int64 {
	if t, err := readBootTime(a.path(ProcStatFile)); err == nil {
		return t
	}
	return a.started.UnixMicro()
}

func readBootTime(path string) (int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, err
	}
	defer func() { _ = f.Close() }()
	s := bufio.NewScanner(f)
	for s.Scan() {
		rest, ok := strings.CutPrefix(s.Text(), "btime ")
		if !ok {
			continue
		}
		secs, err := strconv.ParseInt(strings.TrimSpace(rest), 10, 64)
		if err != nil || secs < 0 || secs > proto.MaxSafeInteger/int64(time.Second/time.Microsecond) {
			return 0, fmt.Errorf("bad btime %q", rest)
		}
		return secs * int64(time.Second/time.Microsecond), nil
	}
	if err := s.Err(); err != nil {
		return 0, err
	}
	return 0, fmt.Errorf("%s has no btime", path)
}

func readLimited(path string, limit int64) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	var buf bytes.Buffer
	if _, err := buf.ReadFrom(io.LimitReader(f, limit+1)); err != nil {
		return nil, err
	}
	if int64(buf.Len()) > limit {
		return nil, fmt.Errorf("%s is larger than %d bytes", path, limit)
	}
	return buf.Bytes(), nil
}
