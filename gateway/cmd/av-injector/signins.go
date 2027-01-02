package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"github.com/iRavenIO/aviary/gateway/internal/inject"
)

// readSignIns reads from the definitions of the agents where the value of each way to sign in goes. Without the folder there
// is none. A way with more than one host is passed by: a sealed value goes to one.
func readSignIns(dir string) (map[inject.SignIn]inject.SignInUse, error) {
	files, err := filepath.Glob(filepath.Join(dir, "*.json"))
	if err != nil {
		return nil, err
	}
	out := map[inject.SignIn]inject.SignInUse{}
	for _, file := range files {
		b, err := os.ReadFile(file)
		if err != nil {
			return nil, err
		}
		var agent struct {
			Credentials []struct {
				Slot    string   `json:"slot"`
				Hosts   []string `json:"hosts"`
				Choices []struct {
					ID      string    `json:"id"`
					Header  string    `json:"header"`
					Format  string    `json:"format"`
					Gateway *struct{} `json:"modelGateway"`
				} `json:"choices"`
			} `json:"credentials"`
		}
		if err := json.Unmarshal(b, &agent); err != nil {
			return nil, fmt.Errorf("%s: %w", file, err)
		}
		for _, slot := range agent.Credentials {
			if len(slot.Hosts) != 1 {
				continue
			}
			for _, c := range slot.Choices {
				way, use := inject.SignIn{Slot: slot.Slot, Choice: c.ID}, inject.SignInUse{Host: slot.Hosts[0], Header: c.Header, Format: c.Format}
				if c.Gateway != nil {
					use.Host, use.Named = "", true
				}
				if other, twice := out[way]; twice && other != use {
					return nil, fmt.Errorf("%s: the sign-in %s of %s goes to another place in another definition", file, c.ID, slot.Slot)
				}
				out[way] = use
			}
		}
	}
	return out, nil
}
