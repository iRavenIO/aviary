package seed

import (
	"encoding/json"
	"fmt"
)

// PinsFile is the name of the pins in the templates folder. The app ships the file, and the
// daemon puts it into the image key: the pins are compiled into the image builder, so nothing
// else the daemon can read changes with a new checksum in pins.go.
const PinsFile = "pins.json"

// pinsDocument is the content of PinsFile. An agent's own pins stand apart from the shared ones,
// so a new pin of one agent does not make the images of the other out of date.
type pinsDocument struct {
	Agents map[string]any `json:"agents"`
	Shared map[string]any `json:"shared"`
}

// Document returns p as the bytes of PinsFile.
func (p Pins) Document() ([]byte, error) {
	b, err := json.MarshalIndent(pinsDocument{
		Agents: map[string]any{AgentClaudeCode: p.ClaudeCode, AgentCodex: p.Codex},
		Shared: map[string]any{
			"node": p.Node, "chromium": p.Chromium, "chromeDevtoolsMCP": p.ChromeDevtoolsMCP,
		},
	}, "", "  ")
	if err != nil {
		return nil, fmt.Errorf("seed: write the pins: %w", err)
	}
	return append(b, '\n'), nil
}
