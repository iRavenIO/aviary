// Package run is a run of Aviary on a cluster, without the cluster: the types of the run API, the
// states of a run and their moves, the create that can be sent twice, and the driver that takes one
// run of a command from its first state to its last.
//
// The contract is api/run/v1/openapi.yaml in the repository; api.json is a copy of it. A request is
// checked against that copy, so the check and the contract cannot differ.
//
// The package does no input or output. The driver sees the time, the machine, the gateway, the store
// and the policy through the interfaces of parts.go. The keeper (go/keeper) implements them.
package run
