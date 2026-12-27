//go:build !linux

package run

import "context"

// watchCredentialsFolder has no file system events off Linux; the scrub polls.
func watchCredentialsFolder(context.Context, string, chan<- struct{}) bool { return false }
