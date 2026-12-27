//go:build !linux

package browser

import (
	"context"
	"errors"
)

// LaunchChromium needs Linux: the browser runs in the run VM only.
func LaunchChromium(context.Context) (*Pipe, error) {
	return nil, errors.New("browser: chromium runs in the Linux guest only")
}

// profileOwner leaves the owner: there is no user browser off Linux.
func profileOwner() (uid, gid int, err error) { return -1, -1, nil }

// asUser runs f; off Linux there are no file system ids to take.
func asUser(_, _ int, f func() error) error { return f() }
