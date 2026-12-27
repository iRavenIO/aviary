package keeper

import (
	"net/netip"
	"slices"

	"github.com/iRavenIO/aviary/go/link"
	"github.com/iRavenIO/aviary/go/run"
)

// Isolation is what the operator says of the place of a run at the level vm: the RuntimeClass of the machine, and
// the kernel of every node of the cluster. The keeper holds the guest's kernel against it before anything of the run
// is given to the machine.
type Isolation struct {
	RuntimeClass string       `json:"runtime_class"`
	Nodes        []NodeKernel `json:"nodes"`
}

// NodeKernel is what a node says of its kernel.
type NodeKernel struct {
	Name      string   `json:"name"`
	Addresses []string `json:"addresses"`
	Kernel    string   `json:"kernel"`
	BootID    string   `json:"boot_id"`
	// MayRun says that the machine of the run can stand on this node.
	MayRun bool `json:"may_run"`
}

const levelVM = "vm"

// machineKernel is what the start marker says of the kernels of a run at the level vm.
type machineKernel struct{ kernel, node, nodeKernel string }

// shares says why the guest does not run in a machine of its own, or nothing. No node at all may have the guest's
// boot id, and each node that the machine can stand on has to be apart from it (link.SharesKernel). A node where it
// cannot stand does not count with its release. A guest that lies can only be the image of the run itself: this
// check stops a cluster that gives an ordinary container where a VM was asked for, and not an image that was made to
// deceive.
func (i *Isolation) shares(h link.Hello) string {
	if h.Kernel == "" || h.BootID == "" {
		return "its guest program does not say which kernel it runs on"
	}
	for _, n := range i.Nodes {
		if link.SameBoot(n.BootID, h.BootID) {
			return "it runs on the kernel of the node " + n.Name + ", so it is no virtual machine"
		}
		if n.MayRun {
			if why := link.SharesKernel(h.Kernel, h.BootID, n.Kernel, n.BootID); why != "" {
				return why + " " + n.Name
			}
		}
	}
	return ""
}

// nodeAt gives the node with this address, or nothing.
func (i *Isolation) nodeAt(address string) NodeKernel {
	at, err := netip.ParseAddr(address)
	if err != nil {
		return NodeKernel{}
	}
	for _, n := range i.Nodes {
		if slices.ContainsFunc(n.Addresses, func(a string) bool { x, err := netip.ParseAddr(a); return err == nil && x.Unmap() == at.Unmap() }) {
			return n
		}
	}
	return NodeKernel{}
}

// wantsRoot says whether the request asks for root in its machine.
func wantsRoot(r run.Request) bool {
	user, _ := r.Settings[keyUser].(string)
	return user == "root"
}

const keyUser = "run.guest.user"
