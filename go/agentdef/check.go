package agentdef

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
)

// schema is the part of a JSON schema that schemas/agent-definition-v1.schema.json uses.
type schema struct {
	Type       string             `json:"type"`
	Properties map[string]*schema `json:"properties"`
	Required   []string           `json:"required"`
	// Values is the schema of the values of an open object; nil for a closed one.
	Values *schema `json:"values"`
	Items  *schema `json:"items"`
	// MaxItems is the most items of an array; nil is no limit.
	MaxItems *int         `json:"maxItems"`
	Enum     []string     `json:"enum"`
	Pattern  *string      `json:"pattern"`
	Minimum  *json.Number `json:"minimum"`
	Maximum  *json.Number `json:"maximum"`

	match func(string) bool
}

// rootSchema is the schema the types were generated from.
var rootSchema = sync.OnceValues(func() (*schema, error) {
	decoder := json.NewDecoder(strings.NewReader(definitionSchema))
	decoder.DisallowUnknownFields()
	root := new(schema)
	if err := decoder.Decode(root); err != nil {
		return nil, err
	}
	return root, root.compile()
})

func (s *schema) compile() error {
	if s == nil {
		return nil
	}
	if s.Pattern != nil {
		match, err := matcher(*s.Pattern)
		if err != nil {
			return err
		}
		s.match = match
	}
	for _, property := range s.Properties {
		if err := property.compile(); err != nil {
			return err
		}
	}
	return errors.Join(s.Values.compile(), s.Items.compile())
}

// matcher compiles a pattern of the schema. Go's expressions have no lookahead, and the schema uses
// it in one form only: after `^` and a fixed text. Each lookahead is then a pattern of its own for
// what follows that text.
func matcher(pattern string) (func(string) bool, error) {
	at := strings.Index(pattern, "(?=")
	if other := strings.Index(pattern, "(?!"); at < 0 || other >= 0 && other < at {
		at = other
	}
	if at < 0 {
		whole, err := regexp.Compile(pattern)
		if err != nil {
			return nil, err
		}
		return whole.MatchString, nil
	}
	prefix, anchored := strings.CutPrefix(pattern[:at], "^")
	if !anchored || regexp.QuoteMeta(prefix) != prefix {
		return nil, fmt.Errorf("agentdef: a lookahead at an unknown place in %s", pattern)
	}
	type look struct {
		expression *regexp.Regexp
		want       bool
	}
	var looks []look
	rest := pattern[at:]
	for strings.HasPrefix(rest, "(?=") || strings.HasPrefix(rest, "(?!") {
		end := groupEnd(rest)
		if end < 0 {
			return nil, fmt.Errorf("agentdef: an open group in %s", pattern)
		}
		expression, err := regexp.Compile("^(?:" + rest[3:end] + ")")
		if err != nil {
			return nil, err
		}
		looks = append(looks, look{expression, rest[2] == '='})
		rest = rest[end+1:]
	}
	tail, err := regexp.Compile("^(?:" + rest + ")")
	if err != nil {
		return nil, err
	}
	return func(text string) bool {
		text, found := strings.CutPrefix(text, prefix)
		if !found {
			return false
		}
		for _, l := range looks {
			if l.expression.MatchString(text) != l.want {
				return false
			}
		}
		return tail.MatchString(text)
	}, nil
}

// groupEnd is the index of the bracket that closes the group text starts with, or -1.
func groupEnd(text string) int {
	depth, inClass := 0, false
	for i := 0; i < len(text); i++ {
		switch c := text[i]; {
		case c == '\\':
			i++
		case inClass:
			inClass = c != ']'
		case c == '[':
			inClass = true
		case c == '(':
			depth++
		case c == ')':
			if depth--; depth == 0 {
				return i
			}
		}
	}
	return -1
}

// check reads one JSON value and compares it with the schema: every key as it is written and once
// only, every type, every required key, every pattern. No error holds a value, as a secret may have
// been put in the wrong place.
func check(data []byte) error {
	root, err := rootSchema()
	if err != nil {
		return err
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	if err := root.value(decoder, "the definition"); err != nil {
		return err
	}
	if _, err := decoder.Token(); !errors.Is(err, io.EOF) {
		return errors.New("agentdef: text after the definition")
	}
	return nil
}

func (s *schema) value(decoder *json.Decoder, path string) error {
	token, err := decoder.Token()
	if err != nil {
		return fmt.Errorf("agentdef: %s cannot be read: it is not JSON", path)
	}
	wrong := fmt.Errorf("agentdef: %s must be of the type %s", path, s.Type)
	switch token := token.(type) {
	case json.Delim:
		switch {
		case token == '{' && s.Type == "object":
			return s.object(decoder, path)
		case token == '[' && s.Type == "array":
			for i := 0; decoder.More(); i++ {
				if s.MaxItems != nil && i >= *s.MaxItems {
					return fmt.Errorf("agentdef: %s holds more than %d items", path, *s.MaxItems)
				}
				if err := s.Items.value(decoder, path+"["+strconv.Itoa(i)+"]"); err != nil {
					return err
				}
			}
			_, err := decoder.Token()
			return err
		}
		return wrong
	case string:
		switch {
		case s.Type != "string":
			return wrong
		case s.Enum != nil && !slices.Contains(s.Enum, token):
			return fmt.Errorf("agentdef: %s is not one of %s", path, strings.Join(s.Enum, ", "))
		case s.match != nil && !s.match(token):
			return fmt.Errorf("agentdef: %s does not match the pattern %s", path, *s.Pattern)
		}
		return nil
	case json.Number:
		return s.number(token, path, wrong)
	case bool:
		if s.Type != "boolean" {
			return wrong
		}
		return nil
	}
	return wrong
}

func (s *schema) object(decoder *json.Decoder, path string) error {
	seen := map[string]bool{}
	for decoder.More() {
		token, err := decoder.Token()
		if err != nil {
			return fmt.Errorf("agentdef: %s cannot be read: it is not JSON", path)
		}
		key, _ := token.(string)
		if seen[key] {
			return fmt.Errorf("agentdef: %s has the key %q twice", path, key)
		}
		seen[key] = true
		property := s.Properties[key]
		if property == nil {
			property = s.Values
		}
		if property == nil {
			return fmt.Errorf("agentdef: %s has the unknown key %q", path, key)
		}
		if err := property.value(decoder, path+"."+key); err != nil {
			return err
		}
	}
	for _, key := range s.Required {
		if !seen[key] {
			return fmt.Errorf("agentdef: %s has no key %q", path, key)
		}
	}
	_, err := decoder.Token()
	return err
}

func (s *schema) number(token json.Number, path string, wrong error) error {
	number, err := token.Float64()
	if err != nil || s.Type != "integer" && s.Type != "number" {
		return wrong
	}
	if s.Type == "integer" {
		if _, err := token.Int64(); err != nil {
			return wrong
		}
	}
	if s.Minimum != nil {
		if least, err := s.Minimum.Float64(); err != nil || number < least {
			return fmt.Errorf("agentdef: %s is less than %s", path, *s.Minimum)
		}
	}
	if s.Maximum != nil {
		if most, err := s.Maximum.Float64(); err != nil || number > most {
			return fmt.Errorf("agentdef: %s is more than %s", path, *s.Maximum)
		}
	}
	return nil
}
