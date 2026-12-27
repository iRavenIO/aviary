package run

import (
	_ "embed"
	"encoding/json"
	"fmt"
	"sync"
)

// APIVersion is the version of the run API this package speaks.
const APIVersion = "v1alpha1"

//go:embed api.json
var apiJSON []byte

// apiFile is the part of api.json that this package reads.
type apiFile struct {
	Source string `json:"source_sha384"`
	API    struct {
		Errors map[string]struct {
			Status int `json:"status"`
		} `json:"x-aviary-error-codes"`
		States map[string]struct {
			Ended bool `json:"ended"`
		} `json:"x-aviary-run-states"`
		Moves []struct {
			From string `json:"from"`
			To   string `json:"to"`
		} `json:"x-aviary-run-moves"`
		Components struct {
			Parameters map[string]struct {
				Schema any `json:"schema"`
			} `json:"parameters"`
			Schemas map[string]any `json:"schemas"`
		} `json:"components"`
	} `json:"api"`
}

// api returns the embedded contract. A broken copy is a fault of the build, which the tests find.
var api = sync.OnceValue(func() *apiFile {
	var f apiFile
	if err := json.Unmarshal(apiJSON, &f); err != nil {
		panic(fmt.Sprintf("run: api.json: %v", err))
	}
	return &f
})
