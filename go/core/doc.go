// Package core is the part of Aviary on a cluster that keeps the log, the bodies and the files of all runs. A
// keeper sends it what happened over the wire of the package intake; [Core] is the backend of that wire.
//
// A core is one sender: one device id, one installation log, one pair of seal keys. The rules of the log are in
// go/record, whose Writer writes it. What is here is what the Writer leaves to its owner: that nothing is written
// twice or by a keeper of the past, what happens at a full disk, the marks outside the volume, the encrypted
// store, and the change to a new sender after a restore.
package core
