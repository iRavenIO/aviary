package main

import "github.com/iRavenIO/aviary/guest/linux/internal/vsock"

// useVsock wires the vsock transport: the guest listens on
// the channel ports through bind, and only the host's CID passes the
// peer check. Only a Linux build calls it with the kernel's
// bind, so a build for another system keeps "no vsock listener".
func useVsock(bind vsock.Bind) {
	listen = vsock.Listener(bind)
	isHost = vsock.IsHost
}
