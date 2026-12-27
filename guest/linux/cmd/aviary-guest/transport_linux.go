//go:build linux

package main

import "github.com/iRavenIO/aviary/guest/linux/internal/vsock"

func init() {
	useVsock(vsock.KernelBind)
}
