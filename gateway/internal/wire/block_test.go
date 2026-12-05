package wire

import (
	"bytes"
	"os"
	"strconv"
	"strings"
	"testing"
)

// blockFixture is shared with the Swift side
// (daemon/aviaryd/Gateway/Tests/AviaryGatewayTests/FirewallRangesTests.swift).
const blockFixture = "../../../tests/fixtures/gateway/block-ranges.json"

func TestBlockRangesFixture(t *testing.T) {
	want, err := os.ReadFile(blockFixture)
	if err != nil {
		t.Fatal(err)
	}
	m, err := DecodeControl(want)
	if err != nil {
		t.Fatal(err)
	}
	b := m.(BlockRanges)
	if b.Part != 1 || b.Parts != 1 || b.Total != 4 || len(b.Ranges) != 4 || b.Ranges[1].Country != "KP" {
		t.Fatalf("%+v", b)
	}
	got, err := Encode(b)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("encode differs:\n%s\n%s", got, want)
	}
	if _, err := DecodeRecord(want); err == nil {
		t.Fatal("block-ranges accepted on the record channel")
	}
}

func TestBlockRangesRefusals(t *testing.T) {
	r := func(from, to, reason, country string) string {
		s := `{"from":"` + from + `","to":"` + to + `","reason":"` + reason + `"`
		if country != "" {
			s += `,"country":"` + country + `"`
		}
		return s + `}`
	}
	good := r("1.0.0.0", "1.0.0.255", "firewall-country", "KP")
	body := func(part, parts, total int, ranges ...string) string {
		return `{"part":` + strconv.Itoa(part) + `,"parts":` + strconv.Itoa(parts) + `,"total":` +
			strconv.Itoa(total) + `,"ranges":[` + strings.Join(ranges, ",") + `]}`
	}
	bad := map[string]string{
		"no ranges":          body(1, 1, 1),
		"null ranges":        `{"part":1,"parts":1,"total":1,"ranges":null}`,
		"part 0":             body(0, 1, 1, good),
		"part above parts":   body(2, 1, 1, good),
		"parts above max":    body(1, MaxBlockParts+1, 1, good),
		"total 0":            body(1, 1, 0, good),
		"total above limit":  body(1, 1, MaxBlockRanges+1, good),
		"extra field":        `{"part":1,"parts":1,"total":1,"ranges":[` + good + `],"x":1}`,
		"range extra field":  `{"part":1,"parts":1,"total":1,"ranges":[{"from":"1.0.0.0","to":"1.0.0.1","reason":"firewall-address","x":1}]}`,
		"from above to":      body(1, 1, 1, r("1.0.0.9", "1.0.0.1", "firewall-address", "")),
		"two families":       body(1, 1, 1, r("1.0.0.0", "2001:db8::", "firewall-address", "")),
		"mapped":             body(1, 1, 1, r("::ffff:1.0.0.0", "::ffff:1.0.0.9", "firewall-address", "")),
		"not canonical v6":   body(1, 1, 1, r("2001:DB8::", "2001:db8::1", "firewall-address", "")),
		"leading zero v4":    body(1, 1, 1, r("01.0.0.0", "1.0.0.1", "firewall-address", "")),
		"zone":               body(1, 1, 1, r("fe80::1%en0", "fe80::2", "firewall-address", "")),
		"cidr":               body(1, 1, 1, r("1.0.0.0/24", "1.0.0.1", "firewall-address", "")),
		"name":               body(1, 1, 1, r("example.com", "1.0.0.1", "firewall-address", "")),
		"unknown reason":     body(1, 1, 1, r("1.0.0.0", "1.0.0.1", "firewall", "")),
		"country no code":    body(1, 1, 1, r("1.0.0.0", "1.0.0.1", "firewall-country", "")),
		"country lower":      body(1, 1, 1, r("1.0.0.0", "1.0.0.1", "firewall-country", "kp")),
		"country three":      body(1, 1, 1, r("1.0.0.0", "1.0.0.1", "firewall-country", "PRK")),
		"address with code":  body(1, 1, 1, r("1.0.0.0", "1.0.0.1", "firewall-address", "KP")),
		"unsorted":           body(1, 1, 2, r("2.0.0.0", "2.0.0.1", "firewall-address", ""), good),
		"overlapping":        body(1, 1, 2, good, r("1.0.0.255", "1.0.1.0", "firewall-address", "")),
		"same range twice":   body(1, 1, 2, good, good),
		"v6 before v4":       body(1, 1, 2, r("2001:db8::", "2001:db8::1", "firewall-address", ""), good),
		"number for address": `{"part":1,"parts":1,"total":1,"ranges":[{"from":1,"to":"1.0.0.1","reason":"firewall-address"}]}`,
	}
	for name, b := range bad {
		if _, err := DecodeControl(frameOf("block-ranges", b)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	// Oversized: one range over the per-frame limit.
	var many []string
	for i := 0; i <= MaxBlockRangesPerFrame; i++ {
		a := strconv.Itoa(i>>8) + "." + strconv.Itoa(i&255) + ".0.0"
		many = append(many, r(a, a, "firewall-address", ""))
	}
	if _, err := DecodeControl(frameOf("block-ranges", body(1, 1, len(many), many...))); err == nil {
		t.Error("a frame over the range limit was accepted")
	}
	if _, err := DecodeControl(frameOf("block-ranges", body(1, 1, len(many)-1, many[:len(many)-1]...))); err != nil {
		t.Errorf("a full frame was refused: %v", err)
	}
	if ChannelOf(TypeBlockRanges) != ControlChannel {
		t.Error("block-ranges is not a control message")
	}
}

// TestBlockRangesFullFrameFits: a frame of the most ranges, at the longest
// text, stays under the frame limit.
func TestBlockRangesFullFrameFits(t *testing.T) {
	m := BlockRanges{Part: 1, Parts: 1, Total: MaxBlockRangesPerFrame}
	for i := 0; i < MaxBlockRangesPerFrame; i++ {
		h := strconv.FormatInt(int64(0x1000+i), 16)
		m.Ranges = append(m.Ranges, BlockRange{
			From: "ffff:ffff:ffff:ffff:ffff:ffff:" + h + ":0",
			To:   "ffff:ffff:ffff:ffff:ffff:ffff:" + h + ":ffff", Reason: BlockReasonCountry, Country: "ZZ",
		})
	}
	p, err := Encode(m)
	if err != nil {
		t.Fatal(err)
	}
	if len(p) > MaxFrameBytes*3/4 {
		t.Fatalf("a full frame is %d bytes", len(p))
	}
	m.Ranges = append(m.Ranges, m.Ranges[0])
	if _, err := Encode(m); err == nil {
		t.Fatal("encoded more than the per-frame limit")
	}
}

// TestInjectorConfigBlockRangesCount: the count of firewall ranges is
// required and inside the limit (review 2, L-4), and it round-trips.
func TestInjectorConfigBlockRangesCount(t *testing.T) {
	for name, body := range map[string]string{
		"missing":  `{"credentials":[],"allowPrivate":[]}`,
		"negative": `{"credentials":[],"allowPrivate":[],"blockRanges":-1}`,
		"too many": `{"credentials":[],"allowPrivate":[],"blockRanges":200001}`,
		"null":     `{"credentials":[],"allowPrivate":[],"blockRanges":null}`,
		"text":     `{"credentials":[],"allowPrivate":[],"blockRanges":"3"}`,
	} {
		if _, err := DecodeControl(frameOf("injector-config", body)); err == nil {
			t.Errorf("%s: taken", name)
		}
	}
	m, err := DecodeControl(frameOf("injector-config", `{"credentials":[],"allowPrivate":[],"blockRanges":200000}`))
	if err != nil || m.(InjectorConfig).BlockRanges != MaxBlockRanges {
		t.Fatalf("%v %v", m, err)
	}
	p, err := Encode(InjectorConfig{BlockRanges: 7})
	if err != nil || !strings.Contains(string(p), `"blockRanges":7`) {
		t.Fatalf("%s %v", p, err)
	}
}
