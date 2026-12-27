package policy

import (
	"fmt"
	"strings"
)

// Step is one of the three steps a document goes through. The first one that finds a fault ends the
// reading.
type Step string

// The steps in their order.
const (
	StepYAML    Step = "yaml"
	StepSchema  Step = "schema"
	StepMeaning Step = "meaning"
)

// Fault is one thing that is wrong in a file, or a warning.
type Fault struct {
	// Path is the key in the file.
	Path Path
	// Line of the file, from 1. 0 when the value stands in no file.
	Line int
	// Reason names the value and what is allowed. It is for a person, and no part of the contract.
	Reason string
}

func (f Fault) String() string {
	at := f.Path.String()
	if at == "" {
		at = "the file"
	}
	if f.Line > 0 {
		at += fmt.Sprintf(" (line %d)", f.Line)
	}
	return at + ": " + f.Reason
}

// InvalidError says that a file is no valid policy, and why. A file that exists and is not valid stops
// every new run; it is never read as "no policy".
type InvalidError struct {
	Step Step
	// Faults has every fault of the step, at least one.
	Faults []Fault
}

func (e *InvalidError) Error() string {
	const most = 8
	var out strings.Builder
	fmt.Fprintf(&out, "the file is not valid (%s)", e.Step)
	for i, fault := range e.Faults {
		if i == most {
			fmt.Fprintf(&out, "; and %d more", len(e.Faults)-most)
			break
		}
		out.WriteString("; " + fault.String())
	}
	return out.String()
}

// invalid gives nil when there is no fault.
func invalid(step Step, faults []Fault) error {
	if len(faults) == 0 {
		return nil
	}
	return &InvalidError{Step: step, Faults: faults}
}
