// Package modelcheck checks a request to a model API against the request
// schema of its endpoint (spec 7.9, ruling G9) and the credential headers
// against the run's placeholder (ruling G5, "foreign credential").
//
// The package is pure: it reads no file after Load, keeps no state, writes no
// log and never puts a header value into a result or an error. av-proxy calls
// Check with the schema id of the matching rule, the request headers and the
// buffered body.
package modelcheck

import (
	"fmt"
	"strconv"
	"strings"
	"unicode/utf8"
)

// Limits of a checked body (ruling G17: starting values in named constants).
const (
	// MaxBodyBytes is the largest body checked. It matches the model API
	// body limit of spec 10.10 (32 MiB). A larger body is denied.
	MaxBodyBytes = 32 << 20
	// MaxDepth limits the nesting of arrays and objects.
	MaxDepth = 64
	// MaxArrayItems limits the items of one array.
	MaxArrayItems = 100_000
	// MaxObjectMembers limits the members of one object.
	MaxObjectMembers = 10_000
	// MaxFieldNameBytes limits a field name copied from the body into a
	// result. A longer name is cut.
	MaxFieldNameBytes = 64
	// MaxPlaceholderBytes limits a placeholder in a credential header.
	MaxPlaceholderBytes = 128
)

var bodyLimits = parseLimits{
	maxBytes: MaxBodyBytes, maxDepth: MaxDepth, maxArray: MaxArrayItems, maxMembers: MaxObjectMembers,
}

// Reason says why a request was denied. It is a fixed text.
type Reason string

const (
	ReasonUnknownSchema     Reason = "unknown schema"
	ReasonMisconfigured     Reason = "checker not configured"
	ReasonForeignCredential Reason = "foreign credential"
	ReasonTooLarge          Reason = "body too large"
	ReasonMalformed         Reason = "malformed body"
	ReasonDuplicateKey      Reason = "duplicate key"
	ReasonUnknownField      Reason = "unknown field"
	ReasonServerSideField   Reason = "server-side state"
	ReasonMissingField      Reason = "missing field"
	ReasonWrongType         Reason = "wrong type"
	ReasonServerSideBlock   Reason = "server-side content block"
	ReasonUnknownBlock      Reason = "content block type not allowed"
	ReasonFileReference     Reason = "file reference"
	ReasonServerSideTool    Reason = "server-side tool"
	ReasonUnknownTool       Reason = "tool type not allowed"
	ReasonEncodedBody       Reason = "compressed body"
)

// Result is the answer of Check. Field names the offending field as a path
// such as tools[2].type; it holds no header value.
type Result struct {
	Allowed bool
	Reason  Reason
	Field   string
}

func allow() Result { return Result{Allowed: true} }

func deny(r Reason, field string) Result { return Result{Reason: r, Field: field} }

// Message is the sentence for the 403 body: it says Aviary, names the field
// and gives the reason. It is empty for an allowed request.
func (r Result) Message() string {
	if r.Allowed {
		return ""
	}
	if r.Field == "" {
		return fmt.Sprintf("Aviary blocked this model API request: %s.", r.Reason)
	}
	return fmt.Sprintf("Aviary blocked this model API request: field %s (%s).", r.Field, r.Reason)
}

// Credentials says how the run's credential headers look.
type Credentials struct {
	// PlaceholderPrefix starts every placeholder of the run (ruling G6:
	// avx_ph_).
	PlaceholderPrefix string
	// HeaderNames are the headers that carry a credential, matched without
	// regard to case (x-api-key, authorization).
	HeaderNames []string
}

// Check checks one model API request. The schema id comes from the matching
// rule. header holds every request header; a key is matched without regard
// to case, and every value of a repeated header is checked. body is the whole
// request body. Check is safe for concurrent use.
func (s *Set) Check(schemaID string, header map[string][]string, cred Credentials, body []byte) Result {
	sc := s.Schema(schemaID)
	if sc == nil {
		return deny(ReasonUnknownSchema, "")
	}
	if r := CheckHeaders(header, cred); !r.Allowed {
		return r
	}
	if r := checkEncoding(header); !r.Allowed {
		return r
	}
	return sc.CheckBody(body)
}

// checkEncoding denies a body with a content-encoding other than identity
// (review B2-8). The checker reads the bytes as they are; a server that
// decompressed them would read another body.
func checkEncoding(header map[string][]string) Result {
	for name, values := range header {
		if !strings.EqualFold(strings.TrimSpace(name), "content-encoding") {
			continue
		}
		for _, v := range values {
			if !strings.EqualFold(strings.Trim(v, " \t"), "identity") {
				return deny(ReasonEncodedBody, "content-encoding")
			}
		}
	}
	return allow()
}

// CheckHeaders denies a request whose credential header holds anything other
// than a placeholder with the run's prefix. The value never appears in the
// result.
func CheckHeaders(header map[string][]string, cred Credentials) Result {
	prefix := cred.PlaceholderPrefix
	if prefix == "" || len(cred.HeaderNames) == 0 || !tokenChars(prefix) {
		return deny(ReasonMisconfigured, "")
	}
	for name, values := range header {
		if !isCredentialHeader(name, cred.HeaderNames) {
			continue
		}
		for _, v := range values {
			if !isPlaceholderValue(v, prefix) {
				return deny(ReasonForeignCredential, "header "+strings.ToLower(fieldName(name)))
			}
		}
	}
	return allow()
}

func isCredentialHeader(name string, names []string) bool {
	for _, n := range names {
		if strings.EqualFold(strings.TrimSpace(name), n) {
			return true
		}
	}
	return false
}

// isPlaceholderValue accepts "<placeholder>" or "<scheme> <placeholder>",
// where the scheme is letters only (Bearer) and the placeholder starts with
// prefix and holds only letters, digits, _ and -. After the prefix a '.' is
// allowed too: the placeholder of the ChatGPT sign-in is shaped like a JWT,
// "<minted>.<payload>.<signature>" in base64url (amendment C88). The
// injector's exact match of the placeholder stays the second check.
//
// Spec is silent: on the form of the scheme. A slot's header format is
// <prefix>{secret} (review A-9), so one word before one space is accepted.
func isPlaceholderValue(v, prefix string) bool {
	v = strings.Trim(v, " \t")
	token := v
	if i := strings.IndexByte(v, ' '); i >= 0 {
		scheme := v[:i]
		token = v[i+1:]
		if scheme == "" || !letters(scheme) {
			return false
		}
	}
	return len(token) > len(prefix) && len(token) <= MaxPlaceholderBytes &&
		strings.HasPrefix(token, prefix) && tokenOrDotChars(token[len(prefix):])
}

func tokenOrDotChars(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] != '.' && !tokenChars(s[i:i+1]) {
			return false
		}
	}
	return true
}

func letters(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') {
			return false
		}
	}
	return true
}

func tokenChars(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') && (c < '0' || c > '9') && c != '_' && c != '-' {
			return false
		}
	}
	return true
}

func hasKind(ks []kind, k kind) bool {
	for _, x := range ks {
		if x == k {
			return true
		}
	}
	return false
}

// hasPrefix reports whether s starts with one of prefixes.
func hasPrefix(prefixes []string, s []byte) bool {
	for _, p := range prefixes {
		if len(s) >= len(p) && string(s[:len(p)]) == p {
			return true
		}
	}
	return false
}

// allowedTool reports whether s is an allowed prefix and an eight-digit date.
func allowedTool(prefixes []string, s []byte) bool {
	for _, p := range prefixes {
		if len(s) == len(p)+8 && string(s[:len(p)]) == p && digitsOnly(s[len(p):]) {
			return true
		}
	}
	return false
}

func digitsOnly(s []byte) bool {
	for _, c := range s {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

func index(at string, i int) string { return at + "[" + strconv.Itoa(i) + "]" }

// fieldName makes a name from the body safe to put in a result: a short name
// of printable ASCII stays as it is, anything else is cut to
// MaxFieldNameBytes and quoted in ASCII.
func fieldName(key string) string {
	plain := key != "" && len(key) <= MaxFieldNameBytes
	for i := 0; plain && i < len(key); i++ {
		c := key[i]
		plain = c > 0x20 && c < 0x7F && c != '"' && c != '\\' && c != '.' && c != '[' && c != ']'
	}
	if plain {
		return key
	}
	if len(key) > MaxFieldNameBytes {
		cut := MaxFieldNameBytes
		for cut > 0 && !utf8.RuneStart(key[cut]) {
			cut--
		}
		key = key[:cut]
	}
	return strconv.QuoteToASCII(key)
}
