package inject

import (
	"strings"
	"testing"
	"time"
)

// Negative: a cookie the site deletes (empty value,
// Max-Age=0, a past Expires) is dropped from the injector and reported to
// aviaryd as a removal with no value; an expired real value never reaches
// the VM.
func TestBrowserCookieRemovalReported(t *testing.T) {
	now := time.Date(2026, 12, 19, 12, 0, 0, 0, time.UTC)
	browserNow = func() time.Time { return now }
	t.Cleanup(func() { browserNow = time.Now })
	const real = "s3cr3t-session-value-0123456789"
	for name, del := range map[string]string{
		"empty":   "sid=; Path=/",
		"max-age": "sid=" + real + "; Path=/; Max-Age=0",
		"expires": "sid=" + real + "; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT",
		"short":   "sid=x; Path=/",
	} {
		t.Run(name, func(t *testing.T) {
			b := &browserStore{}
			b.init()
			b.runScope = "all"
			v, rec, keep := b.setCookie("sid="+real+"; Path=/", "a.example.com")
			if !keep || rec == nil || strings.Contains(v, real) {
				t.Fatalf("set: %q %v %v", v, rec, keep)
			}
			ph := rec.Placeholder
			rec.Wipe()
			out, gone, keep := b.setCookie(del, "a.example.com")
			if !keep || gone == nil || gone.Placeholder != ph || gone.Value.Len() != 0 {
				t.Fatalf("delete: %q %+v", out, gone)
			}
			if gone.Validate() != nil {
				t.Fatalf("the removal record is invalid: %v", gone.Validate())
			}
			if strings.Contains(out, real) {
				t.Fatalf("the VM got the real value: %q", out)
			}
			if len(b.cookies) != 0 || len(b.byKey) != 0 {
				t.Fatal("the injector still holds the cookie")
			}
		})
	}
}

// An expired cookie the injector never held gets no record, and still
// reaches the VM without its value.
func TestBrowserExpiredUnknownCookie(t *testing.T) {
	b := &browserStore{}
	b.init()
	b.runScope = "all"
	out, rec, keep := b.setCookie("sid=s3cr3t-session-value; Max-Age=-1", "a.example.com")
	if !keep || rec != nil || out != "sid=; Max-Age=-1" {
		t.Fatalf("%q %v %v", out, rec, keep)
	}
}

func TestCookieExpired(t *testing.T) {
	now := time.Date(2026, 12, 19, 12, 0, 0, 0, time.UTC)
	for attrs, want := range map[string]bool{
		"":           false,
		"Max-Age=0":  true,
		"max-age=-5": true,
		"Max-Age=60": false,
		"Max-Age=60; Expires=Thu, 01 Jan 1970 00:00:00 GMT": false,
		"Expires=Thu, 01 Jan 1970 00:00:00 GMT":             true,
		"Expires=Thu, 01-Jan-1970 00:00:01 GMT":             true,
		"Expires=Fri, 01 Jan 2100 00:00:00 GMT":             false,
		"Expires=garbage":                                   false,
	} {
		if got := cookieExpired(attrs, now); got != want {
			t.Errorf("%q: %v", attrs, got)
		}
	}
}
