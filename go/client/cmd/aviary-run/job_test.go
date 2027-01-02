package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestAnAgentNeedsAPromptOnlyWithoutATerminal(t *testing.T) {
	prompt := filepath.Join(t.TempDir(), "prompt")
	if err := os.WriteFile(prompt, []byte("do it"), 0o600); err != nil {
		t.Fatal(err)
	}
	for name, one := range map[string]struct {
		options        options
		good, prompted bool
	}{
		"nobody there, no prompt": {options: options{agent: "a"}},
		"nobody there, a prompt":  {options: options{agent: "a", prompt: prompt}, good: true, prompted: true},
		"a terminal, no prompt":   {options: options{agent: "a", terminal: true}, good: true},
		"a terminal and a prompt": {options: options{agent: "a", terminal: true, prompt: prompt}, good: true, prompted: true},
	} {
		j, err := one.options.job(nil)
		if (err == nil) != one.good {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if err == nil && (j.request.Inputs != nil && j.request.Inputs.Prompt != nil) != one.prompted {
			t.Errorf("%s: %+v", name, j.request.Inputs)
		}
	}
}
