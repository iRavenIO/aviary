package policy

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// The network values that the schemas take, and that the gateway or an image build refuses later. A
// policy that forces one would stop every run without a word.

// The most a network rule can hold.
const (
	mostRuleID       = 64
	mostRuleName     = 128
	mostMethods      = 16
	mostPaths        = 64
	mostRulePath     = 1024
	mostRequestBytes = 1 << 30
	usualRequest     = 1 << 20
	loopbackPrefix   = "mac-loopback-"
	methodNames      = " GET HEAD POST PUT PATCH DELETE OPTIONS "
	// countryCodes are the ones of the country table of the gateway. ZZ stands there for "unknown".
	countryCodes = " AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ" +
		" BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM" +
		" DO DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS" +
		" GT GU GW GY HK HM HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN" +
		" KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ" +
		" MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM" +
		" PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST SV" +
		" SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI" +
		" VN VU WF WS XK YE YT ZA ZM ZW "
)

func isWord(words, text string) bool {
	return text != "" && !strings.Contains(text, " ") && strings.Contains(words, " "+text+" ")
}

// network adds what a run refuses in run.network.
func (c *checker) network() {
	base := KeyPath("run", "network")
	bypass := newBypass(c.settings.under("run", "network", "tlsPassthrough"))
	for i, rule := range c.settings.under("run", "network", "allow").items() {
		at := base.Key("allow").Index(i)
		c.rule(rule, at)
		if host, ok := rule.Get("host").Text(); ok && hasRuleLimits(rule) && bypass.meets(host) {
			c.add(at.Key("host"), rule.Get("host"), quoted(host)+
				" is in run.network.tlsPassthrough too, so the limits of the rule cannot hold; take one of the two away")
		}
	}
	c.list(0, "", func(text string) string {
		if domain, ok := strings.CutPrefix(text, "*."); ok && !strings.Contains(domain, ".") {
			return " would take a whole public suffix from inspection; name one of two labels or more, such as *.example.com"
		}
		return ""
	}, "run", "network", "tlsPassthrough")
	c.list(0, "", func(text string) string {
		if !isWord(countryCodes, text) {
			return " is no country the gateway knows; use a code of ISO 3166 with two letters, such as KP"
		}
		return ""
	}, "run", "network", "blockCountries")
}

// unusableBuild gives what an image build refuses. It stops no run.
func unusableBuild(settings Value) []Fault {
	c := checker{settings: settings}
	base := KeyPath("image", "build", "network")
	if mode := settings.under("image", "build", "network", "mode"); mode.kind == Text && !mode.isText("allowlist") {
		c.add(base.Key("mode"), mode, mode.shown()+" is a mode for runs; an image build takes only allowlist")
	}
	for i, rule := range settings.under("image", "build", "network", "allow").items() {
		at := base.Key("allow").Index(i)
		c.rule(rule, at)
		for _, key := range []string{"credential", "schema"} {
			if v := rule.Get(key); v.kind != Absent {
				c.add(at.Key(key), v, "a rule of an image build takes no "+key)
			}
		}
	}
	return c.found
}

// rule holds one network rule to what the gateway takes.
func (c *checker) rule(rule Value, at Path) {
	refuse := func(key, reason string) { c.add(at.Key(key), rule.Get(key), rule.Get(key).shown()+reason) }
	for _, key := range []string{"id", "credential"} {
		if text, _ := rule.Get(key).Text(); len(text) > mostRuleID {
			refuse(key, " is too long; at most 64 characters are allowed")
		}
	}
	if id, _ := rule.Get("id").Text(); strings.HasPrefix(id, loopbackPrefix) {
		refuse("id", " begins with "+loopbackPrefix+", which Aviary keeps for itself")
	}
	if host, ok := rule.Get("host").Text(); ok && !isRuleHost(host) {
		refuse("host", " is no host for a rule; write a name in lower case, or *. with two labels or more, and no address")
	}
	if name, ok := rule.Get("name").Text(); ok && (name == "" || utf8.RuneCountInString(name) > mostRuleName || strings.ContainsFunc(name, unicode.IsControl)) {
		refuse("name", " is no name for a rule; use 1 to 128 characters and no control character")
	}
	methods := rule.Get("methods").items()
	wrong := len(methods) > mostMethods
	for _, method := range methods {
		text, ok := method.Text()
		wrong = wrong || ok && !isWord(methodNames, text)
	}
	if wrong {
		refuse("methods", " has an unknown method, or too many; use"+strings.TrimSuffix(methodNames, " "))
	}
	paths := rule.Get("paths").items()
	wrong = len(paths) > mostPaths
	for _, path := range paths {
		text, _ := path.Text()
		wrong = wrong || len(text) > mostRulePath || strings.ContainsFunc(text, func(r rune) bool { return r <= ' ' || r == 0x7F })
	}
	if wrong {
		refuse("paths", " has too many paths, or one that is too long or holds a blank; at most 64 of 1024 bytes are allowed")
	}
	if rule.Get("maxRequestBytes").more(mostRequestBytes) {
		refuse("maxRequestBytes", " is too much; at most 1073741824 is allowed")
	}
}

// isRuleHost knows a host name in lower case, or *. with one of two labels or more. A name that a
// resolver may read as an address is none, and neither is localhost.
func isRuleHost(host string) bool {
	domain, isDomain := strings.CutPrefix(host, "*.")
	if isDomain {
		host = domain
	}
	labels := strings.Split(host, ".")
	if len(host) > 253 || isDomain && len(labels) < 2 {
		return false
	}
	for _, label := range labels {
		if len(label) > 63 || !onlyOf(label, "abcdefghijklmnopqrstuvwxyz0123456789-") || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
	}
	last := labels[len(labels)-1]
	digits, set := last, "0123456789"
	if hex, ok := strings.CutPrefix(last, "0x"); ok {
		digits, set = hex, set+"abcdef"
	}
	return strings.Trim(digits, set) != "" && last != "localhost"
}

// hasRuleLimits says whether a rule asks for more than its host, which only an inspected connection
// can hold.
func hasRuleLimits(rule Value) bool {
	for _, key := range []string{"credential", "schema"} {
		if text, _ := rule.Get(key).Text(); text != "" {
			return true
		}
	}
	size, isSize := rule.Get("maxRequestBytes").Number()
	return !rule.Get("methods").empty() || !rule.Get("paths").empty() || rule.Get("websocket").isBool(true) ||
		isSize && size != usualRequest
}

// bypass knows which hosts are never inspected.
type bypass struct {
	set *patternSet
	// above has every domain that a host of the list lies in.
	above map[string]bool
}

func newBypass(list Value) bypass {
	b := bypass{above: map[string]bool{}}
	var patterns []string
	for _, item := range list.items() {
		text, ok := item.Text()
		// A longer one is no host name.
		if !ok || len(text) > 255 {
			continue
		}
		patterns = append(patterns, text)
		rest, isDomain := strings.CutPrefix(lower(text), "*.")
		if isDomain {
			b.above[rest] = true
		}
		for more := true; more; {
			if _, rest, more = strings.Cut(rest, "."); more {
				b.above[rest] = true
			}
		}
	}
	b.set = newPatternSet(patterns, true)
	return b
}

// meets says whether a host name can match both the pattern and the list.
func (b bypass) meets(host string) bool {
	if domain, ok := strings.CutPrefix(lower(host), "*."); ok {
		return b.above[domain] || b.set.covers(host)
	}
	return b.set.matches(host)
}
