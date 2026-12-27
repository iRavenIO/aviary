package defaults

import "strings"

// value is the value at a dotted key, or nil.
func value(tree map[string]any, key string) any {
	var v any = tree
	for _, step := range strings.Split(key, ".") {
		m, ok := v.(map[string]any)
		if !ok {
			return nil
		}
		v = m[step]
	}
	return v
}

// replace puts v at a dotted key that check saw to be there.
func replace(tree map[string]any, key string, v any) {
	steps := strings.Split(key, ".")
	for _, step := range steps[:len(steps)-1] {
		tree = tree[step].(map[string]any)
	}
	tree[steps[len(steps)-1]] = v
}

// stringList is the list of strings at a dotted key.
func stringList(tree map[string]any, key string) ([]string, bool) {
	list, ok := value(tree, key).([]any)
	if !ok {
		return nil, false
	}
	out := make([]string, 0, len(list))
	for _, item := range list {
		text, ok := item.(string)
		if !ok {
			return nil, false
		}
		out = append(out, text)
	}
	return out, true
}

func clone(v any) any {
	switch v := v.(type) {
	case map[string]any:
		out := make(map[string]any, len(v))
		for k, item := range v {
			out[k] = clone(item)
		}
		return out
	case []any:
		out := make([]any, len(v))
		for i, item := range v {
			out[i] = clone(item)
		}
		return out
	}
	return v
}
