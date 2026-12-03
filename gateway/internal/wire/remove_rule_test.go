package wire

import (
	"errors"
	"strings"
	"testing"
)

func TestRemoveRuleRefusals(t *testing.T) {
	bad := map[string]string{
		"missing id":     `{}`,
		"empty id":       `{"id":""}`,
		"upper case id":  `{"id":"Docs"}`,
		"space in id":    `{"id":"a b"}`,
		"long id":        `{"id":"` + strings.Repeat("a", MaxIdentifierBytes+1) + `"}`,
		"number id":      `{"id":5}`,
		"null id":        `{"id":null}`,
		"unknown field":  `{"id":"docs","force":true}`,
		"duplicate key":  `{"id":"docs","id":"docs"}`,
		"a rule instead": `{"rule":{"id":"docs"}}`,
		"array":          `["docs"]`,
	}
	for name, body := range bad {
		if _, err := DecodeControl(frameOf("remove-rule", body)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if _, err := Encode(RemoveRule{ID: "Bad Id"}); err == nil {
		t.Error("encoded a bad id")
	}
	m, err := DecodeControl(frameOf("remove-rule", `{"id":"docs"}`))
	if err != nil || m.(RemoveRule).ID != "docs" {
		t.Fatalf("%v %v", m, err)
	}
	// It is a control message only.
	if _, err := DecodeRecord(frameOf("remove-rule", `{"id":"docs"}`)); err == nil || !errors.Is(err, err) {
		t.Error("remove-rule accepted on the record channel")
	}
}
