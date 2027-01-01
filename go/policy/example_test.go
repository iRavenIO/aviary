package policy_test

import (
	"encoding/json"
	"fmt"

	"github.com/iRavenIO/aviary/go/policy"
)

// Another product makes its table once, and reads and merges its own documents with it.
func ExampleNewTable() {
	key, code := policy.TextValue("key"), policy.TextValue("code")
	most := 480.0
	table, err := policy.NewTable("AccessPolicy",
		policy.Row{Holds: policy.Number, Whole: true, Most: &most,
			Key: policy.Key{Path: "session.minutes", Order: policy.OrderLower, Unwritten: policy.NumberValue(60)}},
		policy.Row{Holds: policy.Text, Words: []string{"key", "code"},
			Key: policy.Key{Path: "signIn.factor", Order: policy.OrderChains, Chains: [][]policy.Value{{key, code}}}})
	if err != nil {
		panic(err)
	}
	read := func(text string) *policy.Policy {
		p, err := table.Read([]byte(text))
		if err != nil {
			panic(err)
		}
		return p
	}
	both, err := policy.MergeLayers(
		policy.Layer{Source: "company", Policy: read(`{schema: 1, kind: AccessPolicy, id: company, version: 1, force: {signIn: {factor: code}}}`)},
		policy.Layer{Source: "group", Policy: read(`{schema: 1, kind: AccessPolicy, id: group, version: 1, force: {signIn: {factor: key}}}`)})
	if err != nil {
		panic(err)
	}
	force, err := json.Marshal(both.Force())
	if err != nil {
		panic(err)
	}
	fmt.Println(string(force))
	// Output: {"signIn":{"factor":"key"}}
}
