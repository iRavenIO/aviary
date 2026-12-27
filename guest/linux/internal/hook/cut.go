package hook

import "github.com/iRavenIO/aviary/guest/linux/internal/sift"

const (
	// TextLimit is the largest text kept whole. 32 KiB.
	TextLimit = sift.TextLimit
	// KeepBytes is what stays of a longer text at its start and at its end.
	KeepBytes = sift.KeepBytes
)

// Cut returns text unchanged when it holds at most TextLimit bytes. Otherwise it returns the
// first and the last KeepBytes with the cut line between them, and true. The cap lives in the
// sift package, which the hook shares.
func Cut(text string) (string, bool) { return sift.Cut(text) }
