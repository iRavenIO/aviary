package main

import "gitlab.com/koushamad/aviary/guest/linux/internal/vsock"

// useVsock wires the vsock transport of plan task 26: the guest listens on
// the four channel ports through bind, and only the host's CID passes the
// peer check (amendment A1). Only a Linux build calls it with the kernel's
// bind, so a build for another system keeps "no vsock listener".
func useVsock(bind vsock.Bind) {
	listen = vsock.Listener(bind)
	isHost = vsock.IsHost
}
