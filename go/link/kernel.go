package link

import (
	"os"
	"strings"
)

// ThisKernel gives the release and the boot id of the kernel that the caller runs on, empty where it cannot be read.
// Every kernel has a boot id of its own, and a container of a node sees that of the node: it cannot give another one
// without a right over /proc, which no container of a run has.
func ThisKernel() (release, bootID string) {
	read := func(path string) string {
		b, err := os.ReadFile(path)
		if err != nil || len(b) > 128 {
			return ""
		}
		return strings.TrimSpace(string(b))
	}
	return read("/proc/sys/kernel/osrelease"), read("/proc/sys/kernel/random/boot_id")
}

// SameBoot says whether two boot ids are those of one kernel. An id that is not known is nobody's.
func SameBoot(a, b string) bool { return a != "" && strings.EqualFold(a, b) }

// SharesKernel says why a guest that names this kernel may run on the kernel of this node, or nothing when it is
// apart from it. It is the one rule of the operator's check and of the keeper's.
func SharesKernel(release, bootID, nodeRelease, nodeBootID string) string {
	switch {
	case release == "" || bootID == "":
		return "the guest does not say which kernel it runs on"
	case nodeRelease == "" || nodeBootID == "":
		return "the node does not say which kernel it runs"
	case SameBoot(bootID, nodeBootID):
		return "it runs on the kernel of the node, so it is no virtual machine"
	case release == nodeRelease:
		return "it sees the same kernel release as the node"
	}
	return ""
}
