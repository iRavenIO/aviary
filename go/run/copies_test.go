package run

import (
	"errors"
	"testing"
)

// A run with a live copy has one source of its files: the folder of the person.
func TestALiveCopyIsTheOnlySourceOfFiles(t *testing.T) {
	t.Parallel()
	base := Request{Program: Program{Kind: KindCommand}, Line: &LineRequest{Channels: []string{"files"}}}
	if err := drivable(base, true, true, true); err != nil {
		t.Errorf("a live copy alone: %v", err)
	}
	files, goesOn, signs := base, base, base
	files.Inputs = &Inputs{Files: &FilesInput{}}
	goesOn.Resumes = "run_1"
	signs.Inputs, signs.Line = files.Inputs, &LineRequest{Channels: []string{"sign"}}
	for name, r := range map[string]Request{"files": files, "a saved state": goesOn} {
		var said *Error
		if err := drivable(r, true, true, true); !errors.As(err, &said) || said.Details["member"] != "line.channels" {
			t.Errorf("%s and a live copy: %v", name, err)
		}
	}
	if err := drivable(signs, true, true, true); err != nil {
		t.Errorf("files and a line for signatures: %v", err)
	}
}
