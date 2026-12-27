package clock

import (
	"fmt"
	"os"
	"time"

	"golang.org/x/sys/unix"
)

const device = "/dev/rtc0"

// machine is the VM itself.
type machine struct{}

func (machine) System() time.Time { return time.Now() }

// Hardware reads the hardware clock, which holds UTC. The device is closed at once: it takes
// one reader at a time.
func (machine) Hardware() (time.Time, error) {
	f, err := os.Open(device)
	if err != nil {
		return time.Time{}, err
	}
	defer func() { _ = f.Close() }()
	t, err := unix.IoctlGetRTCTime(int(f.Fd()))
	if err != nil {
		return time.Time{}, fmt.Errorf("read %s: %w", device, err)
	}
	return time.Date(int(t.Year)+1900, time.Month(t.Mon+1), int(t.Mday),
		int(t.Hour), int(t.Min), int(t.Sec), 0, time.UTC), nil
}

func (machine) SetSystem(t time.Time) error {
	v := unix.NsecToTimeval(t.UnixNano())
	if err := unix.Settimeofday(&v); err != nil {
		return fmt.Errorf("set the system clock: %w", err)
	}
	return nil
}
