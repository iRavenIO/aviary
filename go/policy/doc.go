// Package policy reads an Aviary policy and says what it means for a run, as docs/policy-contract.md of
// the repository fixes it. A policy limits what a run may do, so the package follows the contract and
// takes the stricter reading where the contract leaves room.
//
// [Read] reads a policy file and checks it. A file with a fault gives an [InvalidError] and no policy.
// [NoPolicy] stands for a place that has none; a nil [Policy] never does.
//
// [Fold] makes the settings of a run from the levels and the policy. [Policy.Lock] says before a fold
// what the policy says about one key, and [Policy.ForcedWithoutMeaning] which forced keys mean nothing
// in a place. [Keys] is the key table, made from the schemas of the repository.
package policy
