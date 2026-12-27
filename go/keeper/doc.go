// Package keeper drives one run on a cluster from its keeper pod. It joins the driver of go/run with the
// machine, over the link of go/link, and with the three helpers of the gateway, over named sockets.
//
// Three rules hold everywhere here. What a guest or a helper sends is taken for hostile. A part that
// breaks its protocol, or goes away, ends the run. And nothing passes that cannot be recorded.
package keeper
