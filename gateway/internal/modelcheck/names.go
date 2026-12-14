package modelcheck

// Name checks of the flat rule (flat.go) and the tree checks (metadata.go)
// (third review of C88, T1 to T3). A backend may read a key without regard
// to case or to '_', '-' and '.', so names are compared normalized: ASCII
// lower case, with '_', '-', '.' and white space removed.

// maxNormBytes bounds a normalized name; a longer name is compared by its
// first maxNormBytes bytes for a prefix and never equals a listed name.
const maxNormBytes = 64

// norm writes the normalized form of s into buf and reports whether it was
// cut short.
func norm(buf *[maxNormBytes]byte, s []byte) ([]byte, bool) {
	n := 0
	for _, c := range s {
		switch {
		case c == '_' || c == '-' || c == '.' || c == ' ' || c == '\t' || c == '\n' || c == '\r':
			continue
		case c >= 'A' && c <= 'Z':
			c += 'a' - 'A'
		}
		if n == maxNormBytes {
			return buf[:n], true
		}
		buf[n] = c
		n++
	}
	return buf[:n], false
}

// bannedNames are refused as keys in the flat rule and the trees: tool,
// file and connector members (T2).
var bannedNames = map[string]bool{
	"tool": true, "tools": true, "toolchoice": true, "fileid": true, "fileids": true,
	"fileurl": true, "inputfile": true, "imageurl": true, "inputimage": true,
	"mcpservers": true, "mcp": true, "connectors": true,
}

// requestNames are request-level settings a configuration_update may not
// carry (T1): server-side state, tool choice and output settings.
var requestNames = map[string]bool{
	"conversation": true, "prompt": true, "background": true, "store": true,
	"previousresponseid": true, "toolchoice": true, "include": true, "tools": true,
	"paralleltoolcalls": true, "instructions": true, "servicetier": true, "metadata": true,
	"text": true,
}

// stateNames are refused as keys in the trees too: they carry server-side
// state (deniedFields and previous_response_id).
var stateNames = map[string]bool{
	"conversation": true, "prompt": true, "background": true, "previousresponseid": true,
}

// normPrefix reports whether the normalized name has one of the normalized
// prefixes.
func normPrefix(prefixes []string, name []byte) bool {
	for _, p := range prefixes {
		if len(name) >= len(p) && string(name[:len(p)]) == p {
			return true
		}
	}
	return false
}

// normList normalizes each name of a schema list.
func normList(names []string) []string {
	out := make([]string, 0, len(names))
	for _, n := range names {
		var buf [maxNormBytes]byte
		b, _ := norm(&buf, []byte(n))
		out = append(out, string(b))
	}
	return out
}

// nameIn reports whether the normalized s is a name of set.
func nameIn(set map[string]bool, s []byte) bool {
	var buf [maxNormBytes]byte
	b, cut := norm(&buf, s)
	return !cut && set[string(b)]
}

// toolName reports whether the normalized s is or starts with a server-side
// tool prefix.
func (sc *Schema) toolName(s []byte) bool {
	var buf [maxNormBytes]byte
	b, _ := norm(&buf, s)
	return normPrefix(sc.responseTools.deniedNorm, b)
}

// bannedKey reports whether a key is refused in the flat rule and the
// trees; withState adds stateNames, withRequest adds requestNames.
func (sc *Schema) bannedKey(key []byte, withState, withRequest bool) bool {
	return nameIn(bannedNames, key) || sc.toolName(key) ||
		(withState && nameIn(stateNames, key)) || (withRequest && nameIn(requestNames, key))
}

// isTypeKey reports whether a key is "type", compared normalized.
func isTypeKey(key []byte) bool {
	var buf [maxNormBytes]byte
	b, cut := norm(&buf, key)
	return !cut && string(b) == "type"
}
