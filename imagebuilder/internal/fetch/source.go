package fetch

import (
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"strings"
)

// PinnedRelease is the dated release folder of the Ubuntu 24.04 arm64 cloud
// image that the app downloads. It changes only by a commit, never to a
// folder that moves such as "current".
//
// Read from Ubuntu's server by the managing session on 20 November 2026 (plan
// section 1, "Pin sources"). The image's SHA-256 is not pinned here: it is
// read from the folder's SHA256SUMS after its signature passes.
const PinnedRelease = "release-20261017"

// Pinned is the source the app downloads from. The host is the one spec 8.3
// step 1 names; the folder and the file name are those of plan section 1,
// not those of the spike 1 script.
var Pinned = Source{
	BaseURL: "https://cloud-images.ubuntu.com/releases/noble/",
	Release: PinnedRelease,
	Image:   "ubuntu-24.04-server-cloudimg-arm64.img",
}

// Source names one OS image in one release folder.
type Source struct {
	// BaseURL is the folder that holds the dated release folders. It ends in "/".
	BaseURL string
	// Release is the dated release folder.
	Release string
	// Image is the image's file name inside the release folder.
	Image string
}

// Names of the files beside the image in a release folder.
const (
	SumsName      = "SHA256SUMS"
	SignatureName = "SHA256SUMS.gpg"
)

// Spec is silent on the form of a release folder name. A dated folder is
// eight digits for the date, optionally a point and a serial number, and
// optionally the prefix "release-". Anything else, such as "current", is
// refused, because it can move.
var releasePattern = regexp.MustCompile(`^(release-)?[0-9]{8}(\.[0-9]+)?$`)

var imagePattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]*$`)

// ErrNoRelease means no release folder is pinned yet.
var ErrNoRelease = errors.New("no release folder is pinned")

// Validate checks the source before anything is fetched.
func (s Source) Validate() error {
	if s.Release == "" {
		return ErrNoRelease
	}
	if !releasePattern.MatchString(s.Release) {
		return fmt.Errorf("release folder %q is not a dated folder", s.Release)
	}
	if !imagePattern.MatchString(s.Image) || s.Image == SumsName || s.Image == SignatureName {
		return fmt.Errorf("image name %q is not allowed", s.Image)
	}
	u, err := url.Parse(s.BaseURL)
	if err != nil {
		return fmt.Errorf("base address: %w", err)
	}
	if u.Scheme != "https" || u.Host == "" {
		return fmt.Errorf("base address %q is not HTTPS", s.BaseURL)
	}
	if u.User != nil || u.RawQuery != "" || u.Fragment != "" || !strings.HasSuffix(u.Path, "/") {
		return fmt.Errorf("base address %q must be a plain folder address ending in /", s.BaseURL)
	}
	return nil
}

// FolderURL is the address of the release folder, ending in "/".
func (s Source) FolderURL() string { return s.BaseURL + s.Release + "/" }

// ImageURL is the address of the image.
func (s Source) ImageURL() string { return s.FolderURL() + s.Image }

// SumsURL is the address of SHA256SUMS.
func (s Source) SumsURL() string { return s.FolderURL() + SumsName }

// SignatureURL is the address of the detached signature of SHA256SUMS.
func (s Source) SignatureURL() string { return s.FolderURL() + SignatureName }
