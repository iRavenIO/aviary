package pairsock

import "golang.org/x/sys/unix"

// peerUID returns the user the kernel noted for the other end of fd. No
// helper starts over named sockets on a Mac; this lets the tests run there.
func peerUID(fd int) (uint32, error) {
	c, err := unix.GetsockoptXucred(fd, unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
	if err != nil {
		return 0, err
	}
	return c.Uid, nil
}
