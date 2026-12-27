// Package link carries byte streams between the guest program of a run in a pod and the keeper of that
// run. It knows streams and bytes. What a stream means is for its two ends to agree by its label.
//
// A link has two connections, called lanes: [Frames] for the frames of the program's network and [Main]
// for everything else. So a full download cannot hold back the other. Inside a lane a stream of class
// [Control] goes before every other, and only a bounded number of bytes is on its way at one time. A Stop
// therefore waits behind [Config.InFlight] bytes and one frame, however much is waiting to be sent.
//
// Only the guest dials ([Guest]). The keeper takes connections ([Keeper], [Link.Attach], [Link.Serve]).
// Both prove a key made for this run, and each knows the other's key in advance as a [Pin]. No name and no
// authority is trusted.
//
// When a connection breaks, the guest dials again. The streams of [Main] go on: nothing is lost or
// repeated. The streams of [Frames] end with [ErrCut], since old network frames are of no use. A link that
// does not come back in time ends with [ErrGone]. [Link.WaitState] tells of each break.
//
// The other end is treated as hostile. Every length is checked before memory is reserved, everything a
// peer can make this end keep has a limit, and every wait on a peer has a deadline. SPEC.md beside this
// file fixes the bytes.
package link
