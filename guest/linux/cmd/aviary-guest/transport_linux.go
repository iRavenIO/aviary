//go:build linux

package main

import "gitlab.com/koushamad/aviary/guest/linux/internal/vsock"

func init() {
	useVsock(vsock.KernelBind)
}
