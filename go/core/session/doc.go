// Package session is the connection to a core: TLS 1.3 with a hybrid group, in which both ends prove a key.
//
// The keys of TLS are in certificates that sign themselves and name nobody. Only the key counts. The core knows
// the other end by the pin of its key, which it reads in what the operator wrote. The other end knows the core
// by the fingerprint of its seal keys: the first answer on each connection is a statement, signed with them,
// that the key of this TLS is the core's. So the core can make a new key of TLS at each start, and there is one
// thing to pin for keepers and for clients.
package session
