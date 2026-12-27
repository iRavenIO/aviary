package streamread

import (
	"errors"
	"strings"
	"testing"
)

var testLimits = Limits{MaxDepth: 8, MaxObjectKeys: 4, MaxKeyBytes: 5}

func skipAll(data string) error {
	l := NewLexer([]byte(data), testLimits)
	if err := l.Skip(); err != nil {
		return err
	}
	return l.End()
}

func TestLexerAcceptsStrictJSON(t *testing.T) {
	for _, s := range []string{
		`{}`, `[]`, `{"a":[1,-2.5e+3,true,false,null,"xé😀"]}`,
		` { "a" : 0 } `, `"\"\\\/\b\f\n\r\t"`,
	} {
		if err := skipAll(s); err != nil {
			t.Errorf("%s: %v", s, err)
		}
	}
}

// Every refusal the decoders rely on: hostile input never passes as JSON.
func TestLexerRefusesHostileInput(t *testing.T) {
	cases := map[string]struct {
		in   string
		want error
	}{
		"duplicate key":         {`{"a":1,"a":2}`, ErrDup},
		"keys at the limit":     {`{"a":1,"b":1,"c":1,"d":1}`, nil},
		"too many keys":         {`{"a":1,"b":1,"c":1,"d":1,"e":1}`, ErrShape},
		"lone high surrogate":   {`"\ud83d"`, ErrSyntax},
		"lone low surrogate":    {`"\ude00"`, ErrSyntax},
		"bad UTF-8":             {"\"\xff\"", ErrUTF8},
		"control character":     {"\"a\x01\"", ErrSyntax},
		"trailing value":        {`{} {}`, ErrSyntax},
		"leading zero":          {`01`, ErrSyntax},
		"bare minus":            {`-`, ErrSyntax},
		"unclosed string":       {`"abc`, ErrSyntax},
		"unclosed object":       {`{"a":1`, ErrSyntax},
		"trailing comma":        {`[1,]`, ErrSyntax},
		"one level too deep":    {strings.Repeat("[", 9) + strings.Repeat("]", 9), ErrDepth},
		"deep inside an object": {`{"a":` + strings.Repeat("[", 8) + strings.Repeat("]", 8) + `}`, ErrDepth},
		"bad escape":            {`"\x"`, ErrSyntax},
		"short unicode escape":  {`"\u12"`, ErrSyntax},
		"bad word":              {`tru`, ErrSyntax},
		"empty input":           {``, ErrSyntax},
	}
	for name, tc := range cases {
		err := skipAll(tc.in)
		if tc.want == nil {
			if err != nil {
				t.Errorf("%s: %v, want none", name, err)
			}
			continue
		}
		if !errors.Is(err, tc.want) {
			t.Errorf("%s: %v, want %v", name, err, tc.want)
		}
	}
	// The limit is exact: MaxDepth levels pass.
	if err := skipAll(strings.Repeat("[", 8) + strings.Repeat("]", 8)); err != nil {
		t.Errorf("MaxDepth levels: %v", err)
	}
}

// A duplicate is found also when the small key list turns into a map.
func TestLexerDuplicateInBigObject(t *testing.T) {
	lim := Limits{MaxDepth: 4, MaxObjectKeys: 100, MaxKeyBytes: 16}
	var b strings.Builder
	b.WriteString("{")
	for i := 0; i < 20; i++ {
		b.WriteString(`"k` + string(rune('a'+i)) + `":1,`)
	}
	b.WriteString(`"kc":2}`)
	l := NewLexer([]byte(b.String()), lim)
	if err := l.Skip(); !errors.Is(err, ErrDup) {
		t.Fatalf("got %v, want ErrDup", err)
	}
}

// Keys are cut at MaxKeyBytes; two keys equal in their kept prefix count as
// a duplicate, so a long key can not hide a second value.
func TestLexerKeyCut(t *testing.T) {
	err := skipAll(`{"abcdeX":1,"abcdeY":2}`)
	if !errors.Is(err, ErrDup) {
		t.Fatalf("got %v, want ErrDup", err)
	}
}

func TestLexerStrLimitKeepsWholeCharacters(t *testing.T) {
	l := NewLexer([]byte(`"aéb"`), testLimits)
	out, cut, err := l.Str(2)
	if err != nil || !cut || string(out) != "a" {
		t.Fatalf("got %q %v %v", out, cut, err)
	}
	l = NewLexer([]byte(`"abc"`), testLimits)
	out, cut, err = l.Str(-1)
	if err != nil || cut || string(out) != "abc" {
		t.Fatalf("got %q %v %v", out, cut, err)
	}
}

func TestLexerCountTextBoolean(t *testing.T) {
	l := NewLexer([]byte(`[12,-1,1.5,99999999999999999,"s",true,null]`), testLimits)
	var got []string
	err := l.Array(func(i int) error {
		switch i {
		case 0, 1, 2, 3:
			n, ok, err := l.Count()
			if ok {
				got = append(got, "n")
				if n != 12 {
					t.Errorf("count %d", n)
				}
			} else {
				got = append(got, "-")
			}
			return err
		case 4:
			s, _, ok, err := l.Text(-1)
			if !ok || string(s) != "s" {
				t.Errorf("text %q", s)
			}
			return err
		case 5:
			v, ok, err := l.Boolean()
			if !ok || !v {
				t.Errorf("boolean")
			}
			return err
		}
		_, ok, err := l.Boolean()
		if ok {
			t.Errorf("null read as a boolean")
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(got, "") != "n---" {
		t.Fatalf("counts %v", got)
	}
}

// A caller that reads a cut-out span sets Depth so the bound holds over the
// whole value.
func TestLexerStartDepth(t *testing.T) {
	l := NewLexer([]byte(`[[[]]]`), testLimits)
	l.Depth = 6
	if err := l.Skip(); !errors.Is(err, ErrDepth) {
		t.Fatalf("got %v, want ErrDepth", err)
	}
}

func FuzzLexer(f *testing.F) {
	for _, s := range []string{`{"a":[1,"b",{"c":null}]}`, `"😀"`, `[[[[[[[[[`} {
		f.Add([]byte(s))
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		l := NewLexer(data, testLimits)
		if l.Skip() == nil {
			_ = l.End()
		}
	})
}
