// Package browser is the agent browser in a run VM: aviary-guest starts
// Chromium as the user browser with the debugging pipe only, and this
// package is the pipe's only client. It serves the agent on
// http://127.0.0.1:9222 and the host on PortBrowser, rewrites message ids so
// that no two clients clash, routes events by session, and applies the
// person's control lock, the page limit, the permissions and the download
// path.
package browser

import (
	"context"
	"io"
	"slices"
)

// Paths, user and start page.
const (
	ChromePath  = "/opt/aviary-browser/chromium/chrome"
	HomeDir     = "/var/lib/aviary-browser"
	ProfileDir  = "/var/lib/aviary-browser/profile"
	DownloadDir = "/home/agent/Downloads"
	StartURL    = "https://iraven.io"
	BrowserUser = "browser"
	BrowserUID  = 1001
	AgentUser   = "agent"
)

// Flags are Chromium's flags. There is no --remote-debugging-port:
// Chromium opens no TCP debugging port, so nothing in the VM but this
// proxy can reach it.
var Flags = []string{
	"--headless=new",
	"--remote-debugging-pipe",
	"--user-data-dir=" + ProfileDir,
	"--disable-quic",
	"--no-first-run",
	"--no-default-browser-check",
	"--password-store=basic",
	"--disable-background-networking",
	"--disable-sync",
	"--metrics-recording-only",
	"--hide-scrollbars",
	"--window-size=1280,800",
	// Headless Chromium draws screencast pictures at the
	// browser's own scale and ignores the deviceScaleFactor of
	// Emulation.setDeviceMetricsOverride for them. The host's scale comes
	// only with a watch, after the launch, so the browser runs at 2 (a
	// Retina Mac); a 1x pane gets the picture scaled down by maxWidth.
	"--force-device-scale-factor=2",
	"--disable-component-update",
	// 0.5.4: sites behind bot filters (Akamai on hackerrank.com) refuse a
	// browser that says it is headless or automated. The User-Agent is a
	// normal Chrome's, without "HeadlessChrome", and navigator.webdriver
	// is not set.
	"--user-agent=" + UserAgent,
	"--disable-blink-features=AutomationControlled",
}

// UserAgent is the User-Agent Chromium sends: a reduced Chrome on Linux.
// The major version follows ChromiumVersion in
// imagebuilder/internal/seed/pins.go; raise both together.
const UserAgent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/161.0.0.0 Safari/537.36"

// Args are the arguments after the program: the flags and the start page
// An empty page is StartURL. The page was checked by
// proto.ValidStartPage, so it is an http or https URL or about:blank and
// never reads as a flag.
func Args(page string) []string {
	if page == "" {
		page = StartURL
	}
	return append(slices.Clone(Flags), page)
}

type startPageKey struct{}

// WithStartPage gives a Launcher the page Chromium's first tab opens.
func WithStartPage(ctx context.Context, page string) context.Context {
	return context.WithValue(ctx, startPageKey{}, page)
}

// StartPageOf is the page WithStartPage put in ctx, or "" (StartURL).
func StartPageOf(ctx context.Context) string {
	page, _ := ctx.Value(startPageKey{}).(string)
	return page
}

// Env is Chromium's environment. Only HOME (where the NSS
// password database lives), PATH and LANG; nothing of aviary-guest's own.
func Env() []string {
	return []string{"HOME=" + HomeDir, "PATH=/usr/bin:/bin", "LANG=C.UTF-8"}
}

// Pipe is Chromium's debugging pipe as the proxy holds it.
type Pipe struct {
	// In is Chromium's fd 3: the proxy writes commands to it.
	In io.WriteCloser
	// Out is Chromium's fd 4: answers and events. It ends when Chromium
	// stops.
	Out io.ReadCloser
	// Stop ends Chromium and waits for it. It is safe to call twice.
	Stop func()
}

// Launcher starts Chromium and returns its pipe. Tests give a fake.
type Launcher func(ctx context.Context) (*Pipe, error)
