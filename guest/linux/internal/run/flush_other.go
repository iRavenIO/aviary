//go:build !linux

package run

// systemFlushOps is nil off Linux: flush then stops nothing and answers with
// synced false. It exists so the guest builds and tests on a development
// machine.
func systemFlushOps() FlushOps { return nil }
