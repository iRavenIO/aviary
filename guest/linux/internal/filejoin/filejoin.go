// Package filejoin joins what the host sends for a file with what is there already. It knows
// formats and never an agent: which file is joined, and how, is the caller's to say.
//
// A file that cannot be joined gives an error, and the caller leaves it as it is.
package filejoin

import (
	"bytes"
	"encoding/json"
	"errors"
)

var errNotObject = errors.New("not a JSON object")

type object = map[string]json.RawMessage

// Key says how one top-level key of a JSON file is joined. A key without a rule is set
// whole.
type Key struct {
	Name string
	// Levels is how many levels below the key are joined name by name: with 1 only the
	// names of the new value are replaced, with 2 only the names inside those.
	Levels int
	// Strict fails the join when the value in the file is not an object. Without it such a
	// value is replaced.
	Strict bool
	// Keep holds the names at the last joined level whose value in the file stays.
	Keep []string
}

// JSON joins two JSON objects.
type JSON struct {
	// KeepOld only adds the top-level keys the file does not have. Keys is not used then.
	KeepOld bool
	Keys    []Key
}

// Join returns old with the keys of add, written with two spaces and a final newline. A file
// that is empty counts as one without a key, so add comes back as it is. It fails when either
// is not a JSON object.
func (j JSON) Join(old, add []byte) ([]byte, error) {
	if len(bytes.TrimSpace(old)) == 0 {
		return add, nil
	}
	base, err := read(old)
	if err != nil {
		return nil, err
	}
	extra, err := read(add)
	if err != nil {
		return nil, err
	}
	for name, value := range extra {
		if _, held := base[name]; held && j.KeepOld {
			continue
		}
		key := j.key(name)
		if key.Levels == 0 {
			base[name] = value
			continue
		}
		have, held := base[name]
		if !held {
			have = json.RawMessage("{}")
		}
		joined, err := key.join(have, value, key.Levels)
		if err != nil {
			if key.Strict {
				return nil, errors.New(name + " is not an object")
			}
			joined = value
		}
		base[name] = joined
	}
	out, err := json.MarshalIndent(base, "", "  ")
	if err != nil {
		return nil, err
	}
	return append(out, '\n'), nil
}

func (j JSON) key(name string) Key {
	for _, key := range j.Keys {
		if key.Name == name && !j.KeepOld {
			return key
		}
	}
	return Key{}
}

// join puts the names of add into old, levels deep. Below the first level a value that is not
// an object is replaced.
func (k Key) join(old, add json.RawMessage, levels int) (json.RawMessage, error) {
	have, err := read(old)
	if err != nil {
		return nil, err
	}
	put, err := read(add)
	if err != nil {
		return nil, err
	}
	for name, value := range put {
		current, held := have[name]
		if levels > 1 && held {
			if joined, err := k.join(current, value, levels-1); err == nil {
				value = joined
			}
		}
		if levels == 1 && held && k.keeps(name) {
			continue
		}
		have[name] = value
	}
	return json.Marshal(have)
}

func (k Key) keeps(name string) bool {
	for _, kept := range k.Keep {
		if kept == name {
			return true
		}
	}
	return false
}

func read(data []byte) (object, error) {
	var out object
	if err := json.Unmarshal(data, &out); err != nil || out == nil {
		return nil, errNotObject
	}
	return out, nil
}

// Block is a part of a text file between two marks, which the host owns.
type Block struct {
	Start, End string
}

// Join puts the block of add, with its marks, in the place of the same block of old, or at the
// end when old has none. The rest of old stays. Without a whole block in add, add replaces the
// file.
func (b Block) Join(old, add []byte) []byte {
	from, to, ok := b.find(add)
	if !ok {
		return add
	}
	block := add[from:to]
	if from, to, ok := b.find(old); ok {
		return bytes.Join([][]byte{old[:from], block, old[to:]}, nil)
	}
	out := append([]byte{}, old...)
	if len(out) > 0 && out[len(out)-1] != '\n' {
		out = append(out, '\n')
	}
	return append(append(out, block...), '\n')
}

// find gives the place of the first start mark and the first end mark behind it.
func (b Block) find(text []byte) (from, to int, ok bool) {
	from = bytes.Index(text, []byte(b.Start))
	if from < 0 {
		return 0, 0, false
	}
	end := bytes.Index(text[from:], []byte(b.End))
	if end < 0 {
		return 0, 0, false
	}
	return from, from + end + len(b.End), true
}
