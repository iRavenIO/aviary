package run

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"unicode/utf8"
)

// maxDepth is how deep a request may nest. The contract needs six; a policy travels as text.
const maxDepth = 32

// maxFields is how many values a request may hold. The largest one the contract allows, with 4,096
// arguments and 1,024 outputs and hosts, stays far below it.
const maxFields = 100_000

// parseStrict reads one JSON value. It refuses what readers can understand in two ways: a member that
// comes twice, bytes that are not UTF-8, and anything after the value.
func parseStrict(data []byte) (any, error) {
	if !utf8.Valid(data) {
		return nil, errors.New("not UTF-8")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	left := maxFields
	v, err := parseValue(dec, 0, &left)
	if err != nil {
		return nil, err
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, errors.New("something follows the value")
	}
	return v, nil
}

func parseValue(dec *json.Decoder, depth int, left *int) (any, error) {
	if depth > maxDepth {
		return nil, errors.New("nested too deep")
	}
	if *left--; *left < 0 {
		return nil, errors.New("too many values")
	}
	t, err := dec.Token()
	if err != nil {
		// The text of the library can quote the input.
		return nil, errors.New("not JSON")
	}
	d, ok := t.(json.Delim)
	if !ok {
		return t, nil
	}
	if d == '[' {
		list := []any{}
		for dec.More() {
			v, err := parseValue(dec, depth+1, left)
			if err != nil {
				return nil, err
			}
			list = append(list, v)
		}
		if _, err := dec.Token(); err != nil {
			return nil, errors.New("not JSON")
		}
		return list, nil
	}
	members := map[string]any{}
	for dec.More() {
		k, err := dec.Token()
		if err != nil {
			return nil, errors.New("not JSON")
		}
		name, ok := k.(string)
		if !ok {
			return nil, errors.New("not JSON")
		}
		if _, twice := members[name]; twice {
			return nil, errors.New("a member comes twice")
		}
		if members[name], err = parseValue(dec, depth+1, left); err != nil {
			return nil, err
		}
	}
	if _, err := dec.Token(); err != nil {
		return nil, errors.New("not JSON")
	}
	return members, nil
}

// canonical returns v, a value of parseStrict, with its members in order, so that equal requests have
// equal bytes. A number keeps its form: 1 and 1.0 differ, and the second request is then refused as a
// conflict, which starts nothing.
func canonical(v any) []byte {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		panic(fmt.Sprintf("run: canonical: %v", err)) // parseStrict gives nothing that cannot be written
	}
	return bytes.TrimSuffix(b.Bytes(), []byte("\n"))
}

// violation is a place where a value breaks its schema. why holds words of the contract only.
type violation struct{ member, why string }

// validate holds v against the schema called name. It knows the keywords the contract uses and
// panics on another one, which the tests find for every schema.
func validate(name string, v any) *violation {
	return check(map[string]any{"$ref": "#/components/schemas/" + name}, v, "")
}

// annotations say something to a reader and check nothing.
var annotations = map[string]bool{
	"description": true, "default": true, "discriminator": true, "contentEncoding": true,
	"contentMediaType": true, "format": true, "x-aviary-text": true, "then": true, "else": true,
	"properties": true, "additionalProperties": true,
}

func check(schema any, v any, at string) *violation {
	if allowed, ok := schema.(bool); ok {
		if allowed {
			return nil
		}
		return &violation{at, "the member is not allowed here"}
	}
	s := schema.(map[string]any)
	for k, arg := range s {
		if annotations[k] {
			continue
		}
		if bad := keyword(s, k, arg, v, at); bad != nil {
			return bad
		}
	}
	return checkMembers(s, v, at)
}

func keyword(s map[string]any, k string, arg, v any, at string) *violation {
	no := func(why string, args ...any) *violation { return &violation{at, fmt.Sprintf(why, args...)} }
	switch k {
	case "$ref":
		target, ok := api().API.Components.Schemas[strings.TrimPrefix(arg.(string), "#/components/schemas/")]
		if !ok {
			panic("run: api.json: no schema " + arg.(string))
		}
		return check(target, v, at)
	case "type":
		if !hasType(arg, v) {
			return no("it has another type")
		}
	case "const":
		if v != arg {
			return no("it has another value than the only one allowed")
		}
	case "enum":
		if !slices.Contains(arg.([]any), v) {
			return no("it is not one of the values allowed")
		}
	case "pattern":
		if t, ok := v.(string); ok && !matches(arg.(string), t) {
			return no("it does not have the right form")
		}
	case "minLength", "maxLength":
		if t, ok := v.(string); ok && outside(k, float64(utf8.RuneCountInString(t)), arg) {
			return no("its length is not allowed")
		}
	case "minItems", "maxItems":
		if t, ok := v.([]any); ok && outside(k, float64(len(t)), arg) {
			return no("the number of its entries is not allowed")
		}
	case "maxProperties":
		if t, ok := v.(map[string]any); ok && outside(k, float64(len(t)), arg) {
			return no("it has too many members")
		}
	case "minimum", "maximum":
		if t, ok := v.(json.Number); ok {
			if n, err := t.Float64(); err != nil || outside(k, n, arg) {
				return no("the number is out of range")
			}
		}
	case "uniqueItems":
		seen := map[string]bool{}
		list, _ := v.([]any)
		for _, e := range list {
			c := string(canonical(e))
			if seen[c] {
				return no("an entry comes twice")
			}
			seen[c] = true
		}
	case "required":
		if m, ok := v.(map[string]any); ok {
			for _, name := range arg.([]any) {
				if _, there := m[name.(string)]; !there {
					return &violation{join(at, name.(string)), "it is missing"}
				}
			}
		}
	case "items":
		list, _ := v.([]any)
		for i, e := range list {
			if bad := check(arg, e, at+"["+strconv.Itoa(i)+"]"); bad != nil {
				return bad
			}
		}
	case "propertyNames":
		m, _ := v.(map[string]any)
		for name := range m {
			if check(arg, name, at) != nil {
				return no("the name of a member does not have the right form")
			}
		}
	case "allOf":
		for _, part := range arg.([]any) {
			if bad := check(part, v, at); bad != nil {
				return bad
			}
		}
	case "oneOf":
		n := 0
		for _, part := range arg.([]any) {
			if check(part, v, at) == nil {
				n++
			}
		}
		if n != 1 {
			return no("it has none of the forms allowed")
		}
	case "if":
		branch := "then"
		if check(arg, v, at) != nil {
			branch = "else"
		}
		if next, ok := s[branch]; ok {
			return check(next, v, at)
		}
	default:
		panic("run: api.json: a keyword this package does not know: " + k)
	}
	return nil
}

// checkMembers holds the members of an object against properties and additionalProperties.
func checkMembers(s map[string]any, v any, at string) *violation {
	m, ok := v.(map[string]any)
	if !ok {
		return nil
	}
	known, _ := s["properties"].(map[string]any)
	rest, limited := s["additionalProperties"]
	for name, e := range m {
		sub, there := known[name]
		if !there {
			if !limited {
				continue
			}
			// The name is the caller's own text, so it stays out of the message and of the place.
			if rest == false {
				return &violation{at, "it has a member that the contract does not know"}
			}
			sub = rest
		}
		if bad := check(sub, e, join(at, name)); bad != nil {
			if !there {
				bad.member = at
			}
			return bad
		}
	}
	return nil
}

func join(at, name string) string {
	if at == "" {
		return name
	}
	return at + "." + name
}

func outside(k string, n float64, limit any) bool {
	l, ok := limit.(float64)
	if !ok {
		panic("run: api.json: a limit that is no number")
	}
	if strings.HasPrefix(k, "min") {
		return n < l
	}
	return n > l
}

// hasType says whether v has one of the types of arg. A whole number is written without a fraction and
// an exponent and fits an int64: a stricter rule than JSON Schema has, since the types here need it.
func hasType(arg, v any) bool {
	if list, ok := arg.([]any); ok {
		return slices.ContainsFunc(list, func(t any) bool { return hasType(t, v) })
	}
	switch arg {
	case "object":
		_, ok := v.(map[string]any)
		return ok
	case "array":
		_, ok := v.([]any)
		return ok
	case "string":
		_, ok := v.(string)
		return ok
	case "boolean":
		_, ok := v.(bool)
		return ok
	case "null":
		return v == nil
	case "integer":
		n, ok := v.(json.Number)
		if !ok {
			return false
		}
		i, err := strconv.ParseInt(string(n), 10, 64)
		// Above 2^53 other readers of the same text see another number.
		return err == nil && math.Abs(float64(i)) <= 1<<53
	}
	panic(fmt.Sprintf("run: api.json: a type this package does not know: %v", arg))
}

// The two patterns of the contract that look ahead, which the regular expressions of Go cannot do.
var lookahead = map[string]func(string) bool{
	`^(?![^\u0000]*/\.\.(/|$))/[^\u0000]*$`: func(s string) bool {
		return strings.HasPrefix(s, "/") && !strings.ContainsRune(s, 0) && !slices.Contains(strings.Split(s, "/"), "..")
	},
	`^(?!root$)[a-z_][a-z0-9_-]{0,31}$`: func(s string) bool {
		return s != "root" && userName.MatchString(s)
	},
}

var userName = regexp.MustCompile(`^[a-z_][a-z0-9_-]{0,31}$`)

var patterns sync.Map // pattern -> *regexp.Regexp

func matches(pattern, s string) bool {
	if f, ok := lookahead[pattern]; ok {
		return f(s)
	}
	re, ok := patterns.Load(pattern)
	if !ok {
		// JSON Schema writes a character as \u0000, Go as \x{0000}.
		re = regexp.MustCompile(unicodeEscape.ReplaceAllString(pattern, `\x{$1}`))
		patterns.Store(pattern, re)
	}
	return re.(*regexp.Regexp).MatchString(s)
}

var unicodeEscape = regexp.MustCompile(`\\u([0-9a-fA-F]{4})`)
