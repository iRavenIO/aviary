package pairsock

import "golang.org/x/sys/unix"

// peerUID returns the user the kernel noted for the other end of fd: at
// connect for the end that connected, at listen for the end that listened.
func peerUID(fd int) (uint32, error) {
	c, err := unix.GetsockoptUcred(fd, unix.SOL_SOCKET, unix.SO_PEERCRED)
	if err != nil {
		return 0, err
	}
	return c.Uid, nil
}
