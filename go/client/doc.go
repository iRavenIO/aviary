// Package client is the client of the run API (api/run/v1): it creates a run, sends what the run waits for,
// follows it, and takes its result and its log.
//
// A place is not believed in two things. A secret is sealed only to a key that the core of the place signed with
// the seal keys that the caller pinned before, and a log is good only when this program checked it with the
// same keys. Text of the program goes to a person through [Clean].
package client
