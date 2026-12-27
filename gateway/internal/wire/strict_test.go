package wire

import (
	"errors"
	"strings"
	"testing"
)

const goodExchange = `{"id":1,"connectionId":1,"ts":5,"method":"GET","host":"a.example","path":"/","bytesUp":0,"bytesDown":0,"decision":"allowed"}`

func TestStrictDecoderRefusals(t *testing.T) {
	deep := strings.Repeat("[", MaxDepth+1) + strings.Repeat("]", MaxDepth+1)
	cases := map[string][]byte{
		"empty":                     {},
		"not an object":             []byte(`[]`),
		"syntax error":              []byte(`{"version":1,`),
		"trailing value":            append(frameOf("stop", `{}`), " {}"...),
		"trailing garbage":          append(frameOf("stop", `{}`), "x"...),
		"trailing comma":            []byte(`{"version":1,"type":"stop","body":{},}`),
		"unknown envelope field":    []byte(`{"version":1,"type":"stop","body":{},"extra":1}`),
		"unknown body field":        frameOf("stop", `{"reason":"a","extra":1}`),
		"key in other case":         []byte(`{"Version":1,"type":"stop","body":{}}`),
		"body key in other case":    frameOf("stop", `{"Reason":"a"}`),
		"duplicate envelope key":    []byte(`{"version":1,"type":"stop","type":"stop","body":{}}`),
		"duplicate body key":        frameOf("stop", `{"reason":"a","reason":"b"}`),
		"duplicate nested key":      frameOf("start", `{"mode":"open","names":[],"policy":{"rules":[],"deny":[],"deny":[],"allowPrivate":[]}}`),
		"duplicate key in raw body": frameOf("connection", `{"id":1,"id":2}`),
		"null body":                 frameOf("stop", `null`),
		"null field":                frameOf("stop", `{"reason":null}`),
		"null list":                 frameOf("start", `{"mode":"open","names":null,"policy":{"rules":[],"deny":[],"allowPrivate":[]}}`),
		"missing version":           []byte(`{"type":"stop","body":{}}`),
		"missing body":              []byte(`{"version":1,"type":"stop"}`),
		"missing required field":    frameOf("exchange", strings.Replace(goodExchange, `"decision":"allowed"`, `"bytesUp":0`, 1)),
		"string for integer":        frameOf("exchange", strings.Replace(goodExchange, `"id":1`, `"id":"1"`, 1)),
		"integer for string":        frameOf("exchange", strings.Replace(goodExchange, `"method":"GET"`, `"method":1`, 1)),
		"fraction for integer":      frameOf("exchange", strings.Replace(goodExchange, `"id":1`, `"id":1.0`, 1)),
		"exponent for integer":      frameOf("exchange", strings.Replace(goodExchange, `"id":1`, `"id":1e0`, 1)),
		"negative for unsigned":     frameOf("exchange", strings.Replace(goodExchange, `"id":1`, `"id":-1`, 1)),
		"overflow":                  frameOf("exchange", strings.Replace(goodExchange, `"ts":5`, `"ts":99999999999999999999`, 1)),
		"bool for string":           frameOf("stop", `{"reason":true}`),
		"object for list":           frameOf("drop-counters", `{"counters":{}}`),
		"string version":            []byte(`{"version":"1","type":"stop","body":{}}`),
		"invalid UTF-8":             frameOf("stop", "{\"reason\":\"\xff\"}"),
		"too deep":                  frameOf("stop", deep),
		"wrong version":             []byte(`{"version":2,"type":"stop","body":{}}`),
		"unknown type":              frameOf("nope", `{}`),
	}
	for name, in := range cases {
		t.Run(name, func(t *testing.T) {
			if m, err := DecodeControl(in); err == nil {
				t.Fatalf("accepted %#v", m)
			}
			if m, err := DecodeRecord(in); err == nil {
				t.Fatalf("accepted %#v", m)
			}
		})
	}
}

func TestStrictDecoderAcceptsGood(t *testing.T) {
	m, err := DecodeRecord(frameOf("exchange", goodExchange))
	if err != nil {
		t.Fatal(err)
	}
	if e := m.(Exchange); e.Method != "GET" || e.Host != "a.example" {
		t.Fatalf("decoded %+v", e)
	}
	// Whitespace around the value is not trailing data.
	if _, err := DecodeControl(append([]byte(" \n"), append(frameOf("stop", `{}`), "\n "...)...)); err != nil {
		t.Fatal(err)
	}
}

func TestSchemaErrorsAreTyped(t *testing.T) {
	_, err := DecodeControl(frameOf("stop", `{"extra":1}`))
	if !errors.Is(err, ErrSchema) {
		t.Fatalf("got %v, want ErrSchema", err)
	}
	_, err = DecodeControl(frameOf("stop", `{"reason":"a\u0000b"}`))
	if !errors.Is(err, ErrInvalid) {
		t.Fatalf("got %v, want ErrInvalid", err)
	}
}
