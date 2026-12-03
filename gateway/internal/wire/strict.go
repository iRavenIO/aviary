package wire

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"reflect"
	"strconv"
	"strings"
	"unicode/utf8"
)

// MaxDepth is the deepest nesting of objects and arrays a frame may hold.
// The deepest message (start: envelope, body, policy, rules, rule, methods)
// needs 6. Ruling G17: a starting value.
const MaxDepth = 10

// ErrSchema wraps every refusal of the strict decoder.
var ErrSchema = errors.New("wire: frame does not match the schema")

func schemaError(path, format string, args ...any) error {
	if path == "" {
		path = "$"
	}
	return fmt.Errorf("%w: %s: %s", ErrSchema, path, fmt.Sprintf(format, args...))
}

// rawValue marks a struct field whose content is checked later, by the
// decoder of the message type. Only the envelope body uses it.
var rawMessageType = reflect.TypeOf(json.RawMessage(nil))

// decodeStrict decodes data into v, a pointer to a struct, and refuses
// anything that the struct's json tags do not describe exactly:
//
//   - invalid UTF-8, a syntax error, or bytes after the value;
//   - a duplicate key at any level;
//   - a key that is not exactly a field's json name (encoding/json alone
//     would accept a key in another letter case);
//   - a missing field whose tag has no omitempty;
//   - null anywhere, and any value of the wrong JSON type;
//   - an integer written with a fraction or exponent, or out of range;
//   - nesting deeper than MaxDepth.
//
// The decoder reads the frame once, as a stream of tokens, against the
// expected type, and sets each value as it goes. It keeps no tree of the
// values and makes no second pass, so a frame is refused at the first unknown
// field or wrong type without reading the rest (review A-7). v is changed
// only when the whole frame is accepted.
//
// Error texts name the field path and the expected type, never a value.
func decodeStrict(data []byte, v any) error {
	if !utf8.Valid(data) {
		return schemaError("", "invalid UTF-8")
	}
	rv := reflect.ValueOf(v)
	if rv.Kind() != reflect.Pointer || rv.IsNil() || rv.Elem().Kind() != reflect.Struct {
		return fmt.Errorf("wire: decodeStrict needs a pointer to a struct")
	}
	out := reflect.New(rv.Elem().Type()).Elem()
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	err := walk(dec, out, "", 0)
	if err == nil {
		if _, terr := dec.Token(); terr != io.EOF {
			err = schemaError("", "trailing bytes after the value")
		}
	}
	if err != nil {
		wipeRaw(out)
		return err
	}
	rv.Elem().Set(out)
	return nil
}

// wipeRaw wipes the raw fields of a struct that was refused: a raw body may
// hold a secret.
func wipeRaw(v reflect.Value) {
	for i := 0; i < v.NumField(); i++ {
		if f := v.Field(i); f.Type() == rawMessageType {
			wipe(f.Bytes())
		}
	}
}

var unmarshalerType = reflect.TypeOf((*json.Unmarshaler)(nil)).Elem()

// walk reads one value from dec, checks it against the type of v and sets v.
// depth is the nesting of the value's parent.
func walk(dec *json.Decoder, v reflect.Value, path string, depth int) error {
	t := v.Type()
	if t == rawMessageType {
		return skipRaw(dec, v, path, depth)
	}
	if reflect.PointerTo(t).Implements(unmarshalerType) {
		// A type with its own JSON form (Secret) is never read from the wire.
		return schemaError(path, "type not supported by the wire format")
	}
	tok, err := dec.Token()
	if err != nil {
		return schemaError("", "invalid JSON")
	}
	if tok == nil {
		return schemaError(path, "null refused")
	}
	if _, ok := tok.(json.Delim); ok && depth+1 > MaxDepth {
		return schemaError("", "nesting deeper than %d", MaxDepth)
	}
	switch t {
	case attrsType:
		return walkAttrs(dec, tok, v, path)
	case bytesType:
		return walkBytes(tok, v, path)
	}
	switch t.Kind() {
	case reflect.Struct:
		if d, ok := tok.(json.Delim); !ok || d != '{' {
			return schemaError(path, "want an object")
		}
		fields := structFields(t)
		seen := make(map[string]bool, len(fields))
		for dec.More() {
			kt, err := dec.Token()
			if err != nil {
				return schemaError("", "invalid JSON")
			}
			key, ok := kt.(string)
			if !ok {
				return schemaError("", "invalid JSON")
			}
			fi, ok := fields[key]
			if !ok {
				// The key is not shown: a sender may put any text there.
				return schemaError(path, "unknown field")
			}
			if seen[key] {
				return schemaError(path, "duplicate key")
			}
			seen[key] = true
			if err := walk(dec, v.Field(fi.index), path+"."+key, depth+1); err != nil {
				return err
			}
		}
		if _, err := dec.Token(); err != nil {
			return schemaError("", "invalid JSON")
		}
		for name, fi := range fields {
			if fi.required && !seen[name] {
				return schemaError(path, "missing field %s", name)
			}
		}
		return nil
	case reflect.Slice:
		if d, ok := tok.(json.Delim); !ok || d != '[' {
			return schemaError(path, "want an array")
		}
		list := reflect.MakeSlice(t, 0, 0)
		for i := 0; dec.More(); i++ {
			e := reflect.New(t.Elem()).Elem()
			if err := walk(dec, e, path+"["+strconv.Itoa(i)+"]", depth+1); err != nil {
				return err
			}
			list = reflect.Append(list, e)
		}
		if _, err := dec.Token(); err != nil {
			return schemaError("", "invalid JSON")
		}
		v.Set(list)
		return nil
	case reflect.String:
		s, ok := tok.(string)
		if !ok {
			return schemaError(path, "want a string")
		}
		v.SetString(s)
		return nil
	case reflect.Bool:
		b, ok := tok.(bool)
		if !ok {
			return schemaError(path, "want a boolean")
		}
		v.SetBool(b)
		return nil
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64:
		n, ok := tok.(json.Number)
		if !ok {
			return schemaError(path, "want an integer")
		}
		i, err := strconv.ParseInt(string(n), 10, t.Bits())
		if err != nil {
			return schemaError(path, "want an integer in range")
		}
		v.SetInt(i)
		return nil
	case reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64:
		n, ok := tok.(json.Number)
		if !ok {
			return schemaError(path, "want an integer")
		}
		u, err := strconv.ParseUint(string(n), 10, t.Bits())
		if err != nil {
			return schemaError(path, "want a non-negative integer in range")
		}
		v.SetUint(u)
		return nil
	}
	return schemaError(path, "type not supported by the wire format")
}

// skipRaw reads a value whose content the decoder of the message type checks
// later (the envelope body) and stores its bytes in v. It checks here only
// that the value is valid JSON, not null, and not nested deeper than MaxDepth
// counted from the top of the frame. It builds no tree.
func skipRaw(dec *json.Decoder, v reflect.Value, path string, depth int) error {
	var raw json.RawMessage
	if err := dec.Decode(&raw); err != nil {
		return schemaError("", "invalid JSON")
	}
	trimmed := bytes.TrimSpace(raw)
	if string(trimmed) == "null" {
		return schemaError(path, "null refused")
	}
	if depth+nesting(trimmed) > MaxDepth {
		wipe(raw)
		return schemaError("", "nesting deeper than %d", MaxDepth)
	}
	v.SetBytes(raw)
	return nil
}

// nesting returns the deepest nesting of objects and arrays in v, which is
// valid JSON.
func nesting(v []byte) int {
	depth, deepest := 0, 0
	inString, escaped := false, false
	for _, c := range v {
		switch {
		case inString:
			switch {
			case escaped:
				escaped = false
			case c == '\\':
				escaped = true
			case c == '"':
				inString = false
			}
		case c == '"':
			inString = true
		case c == '{' || c == '[':
			depth++
			if depth > deepest {
				deepest = depth
			}
		case c == '}' || c == ']':
			depth--
		}
	}
	return deepest
}

type fieldInfo struct {
	index    int
	required bool
	typ      reflect.Type
}

func structFields(t reflect.Type) map[string]fieldInfo {
	out := map[string]fieldInfo{}
	for i := 0; i < t.NumField(); i++ {
		f := t.Field(i)
		tag := f.Tag.Get("json")
		if !f.IsExported() || tag == "-" || tag == "" {
			continue
		}
		name, opts, _ := strings.Cut(tag, ",")
		out[name] = fieldInfo{index: i, required: !strings.Contains(opts, "omitempty"), typ: f.Type}
	}
	return out
}
