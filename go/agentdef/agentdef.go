// Package agentdef holds the types of an agent definition: the JSON file that tells Aviary how a
// coding agent is installed, started and signed in.
//
// The types are generated from schemas/agent-definition-v1.schema.json, as the ones of the Mac's
// daemon are.
package agentdef

import (
	"encoding/json"
	"errors"
)

// Read reads one definition and refuses what its schema refuses: a key that is unknown, wrongly cased
// or there twice, a missing key, a wrong type and a value its pattern does not allow. The rules
// between keys are not checked: the daemon does that where a definition is loaded.
func Read(data []byte) (*Definition, error) {
	if err := check(data); err != nil {
		return nil, err
	}
	definition := new(Definition)
	if err := json.Unmarshal(data, definition); err != nil {
		return nil, errors.New("agentdef: a value is not of the type of the schema")
	}
	return definition, nil
}
