// Package events makes the event rows of a run from what the gateway helpers send: the records of
// the wire (model steps, exchanges, connections, alerts) and the captured bodies, which are joined to
// their exchange. It gives the rows the Mac's daemon gives for the same frames
// (daemon/aviaryd/Gateway/RecordSink.swift and CaptureJoin.swift), so a Timeline reads the same.
package events

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/iRavenIO/aviary/go/record"
)

// The helpers that send records.
const (
	Netstack = "netstack"
	Proxy    = "proxy"
	Injector = "injector"
)

// The limits of the Mac (RecordSink.swift).
const (
	maxSummary    = 200
	maxAttrHost   = 256
	maxAttrPath   = 1024
	maxAttrReason = 512
	maxSearch     = 8 << 10
)

// Row is one event before the log gives it its place in the run.
type Row struct {
	Ts    int64
	EndTs *int64
	// Kind, Origin, Trust and Outcome are the words of the record.
	Kind, Origin, Trust, Outcome string
	ToolUseID                    string
	Summary                      string
	Attrs                        map[string]any
	// Blobs are the bodies of the event, sorted by part. The caller keeps the bytes.
	Blobs []record.Blob
	// Search is the start of the event's text, for a full-text index. It is not in the record.
	Search string
}

// Event is the row as the record writer takes it. The caller sets the run, the number, the hash
// before it and the actor.
func (r Row) Event() (record.Event, error) {
	data, err := json.Marshal(r.Attrs)
	if err != nil {
		return record.Event{}, err
	}
	attrs, err := record.ParsePlain(data, len(data))
	if err != nil {
		return record.Event{}, err
	}
	event := record.Event{
		Ts: r.Ts, EndTs: r.EndTs, Kind: r.Kind, Origin: r.Origin, Trust: r.Trust, Outcome: r.Outcome,
		Summary: r.Summary, Attrs: attrs, Blobs: r.Blobs,
	}
	if r.ToolUseID != "" {
		event.ToolUseID = &r.ToolUseID
	}
	return event, nil
}

// Maker makes the rows of one run. It is not safe for use by several goroutines.
type Maker struct {
	// KeepBodies is run.network.recordBodies of the run.
	KeepBodies bool
	join       captureJoin
	// The connections and exchanges already seen: a repeated record adds no second event.
	connections, exchanges map[int64]bool
}

// NewMaker makes a Maker. newSpool takes the bytes of one captured part; no part is held whole in
// memory unless the spool does.
func NewMaker(newSpool func() Spool) *Maker {
	return &Maker{
		KeepBodies:  true,
		join:        captureJoin{newSpool: newSpool, open: map[uint64]map[string]*partState{}, taken: map[uint64]bool{}},
		connections: map[int64]bool{},
		exchanges:   map[int64]bool{},
	}
}

// Dropped is the number of captured parts lost so far; the caller reports each as a loss of
// "capture" (Loss).
func (m *Maker) Dropped() int { return m.join.dropped }

// Unstored is the number of whole parts a spool could not keep; the caller reports each as a loss
// of "blob".
func (m *Maker) Unstored() int { return m.join.unstored }

// Close ends the run: parts still waiting for their exchange are dropped and counted.
func (m *Maker) Close() { m.join.close() }

// ErrRefused says that a record was not taken: a helper other than the proxy sent a model step or a
// capture, or a model step has an unknown form.
var ErrRefused = errors.New("record refused")

// Record takes one record frame of a helper, as the gateway checked it, and gives the rows it makes.
// Records that make no event give none.
func (m *Maker) Record(helper string, frame []byte) ([]Row, error) {
	code := map[string]int64{Netstack: 1, Proxy: 2, Injector: 3}[helper]
	if code == 0 {
		return nil, fmt.Errorf("unknown helper %q", helper)
	}
	var envelope struct {
		Type string          `json:"type"`
		Body json.RawMessage `json:"body"`
	}
	if err := json.Unmarshal(frame, &envelope); err != nil {
		return nil, err
	}
	// The id of a connection or an exchange with the helper in the low two bits, as on the Mac.
	stored := func(id uint64) int64 { return int64(id<<2) | code }
	switch envelope.Type {
	case "event":
		if helper != Proxy {
			return nil, ErrRefused
		}
		return decoded(envelope.Body, step)
	case "capture":
		if helper != Proxy {
			return nil, ErrRefused
		}
		return decoded(envelope.Body, func(c capture) ([]Row, error) {
			m.join.add(c, m.KeepBodies)
			return nil, nil
		})
	case "exchange":
		return decoded(envelope.Body, func(e exchange) ([]Row, error) {
			return m.exchange(helper, e, stored), nil
		})
	case "connection":
		return decoded(envelope.Body, func(c connection) ([]Row, error) {
			id := stored(c.ID)
			if m.connections[id] {
				return nil, nil
			}
			m.connections[id] = true
			return connectionRows(c, id), nil
		})
	case "alert":
		return decoded(envelope.Body, func(a alert) ([]Row, error) {
			return []Row{alertRow(helper, a, stored)}, nil
		})
	}
	return nil, nil
}

func decoded[T any](body []byte, then func(T) ([]Row, error)) ([]Row, error) {
	var value T
	if err := json.Unmarshal(body, &value); err != nil {
		return nil, err
	}
	return then(value)
}

// Loss is the event of records that were lost. what is one of the words of the record contract;
// detail may be empty.
func Loss(what string, count int, fromTs, toTs int64, detail string) Row {
	reason := map[string]string{
		"queue":      "records not kept after the gateway stopped or the sink closed",
		"row":        "rows that could not be written",
		"blob":       "blobs not stored: no blob folder, or a failed spool write",
		"capture":    "captured parts dropped for order or room",
		"drop-kinds": "drop totals over the limit of kinds per VM",
		"unbound":    "records of a VM with no run",
		"event":      "events that could not be written",
	}[what]
	if reason == "" {
		reason = "records lost"
	}
	if detail != "" {
		reason += ": " + detail
	}
	return lossRow(fmt.Sprintf("Records lost: %d %s", count, what), what, count, fromTs, toTs, fromTs, toTs, reason)
}

func lossRow(summary, what string, count int, ts, endTs, fromTs, toTs int64, reason string) Row {
	return Row{
		Ts: ts, EndTs: &endTs, Kind: "loss", Origin: "host.gateway", Trust: "host", Outcome: "error",
		Summary: cut(summary, maxSummary),
		Attrs: map[string]any{
			"what": what, "count": count, "fromTs": fromTs, "toTs": toTs, "reason": reason,
		},
	}
}

type modelStep struct {
	Ts         int64                      `json:"ts"`
	Kind       string                     `json:"kind"`
	Origin     string                     `json:"origin"`
	Status     string                     `json:"status"`
	ToolUseID  string                     `json:"toolUseId"`
	Summary    string                     `json:"summary"`
	Attrs      map[string]json.RawMessage `json:"attrs"`
	Text       string                     `json:"text"`
	TextCut    bool                       `json:"textCut"`
	MCPServers []struct {
		Server string `json:"server"`
		Tools  int64  `json:"tools"`
		Bytes  int64  `json:"bytes"`
	} `json:"mcpServers"`
}

func step(e modelStep) ([]Row, error) {
	if !slices.Contains([]string{"system", "user", "assistant", "tool", "context"}, e.Kind) ||
		e.Status != "ok" && e.Status != "error" ||
		e.Origin != "request" && e.Origin != "response" {
		return nil, ErrRefused
	}
	attrs := map[string]any{}
	for key, raw := range e.Attrs {
		var text string
		if json.Unmarshal(raw, &text) == nil {
			attrs[key] = text
			continue
		}
		number, err := strconv.ParseInt(string(raw), 10, 64)
		if err != nil {
			return nil, ErrRefused
		}
		attrs[key] = number
	}
	// The row's own members win over the sender's.
	delete(attrs, "mcpServers")
	if len(e.MCPServers) > 0 {
		list := []any{}
		for _, s := range e.MCPServers {
			list = append(list, map[string]any{"server": s.Server, "tools": s.Tools, "bytes": s.Bytes})
		}
		attrs["mcpServers"] = list
	}
	attrs["origin"] = e.Origin
	if e.TextCut {
		attrs["textCut"] = 1
	}
	trust := "host"
	if e.Origin == "request" {
		trust = "agent"
	}
	row := Row{
		Ts: e.Ts, Kind: e.Kind, Origin: "host.gateway", Trust: trust, Outcome: e.Status,
		ToolUseID: e.ToolUseID, Summary: cut(e.Summary, maxSummary), Attrs: attrs,
	}
	if e.Text != "" {
		row.Blobs = []record.Blob{blobOf("text", []byte(e.Text))}
		row.Search = e.Text
		for len(row.Search) > maxSearch {
			_, size := utf8.DecodeLastRuneInString(row.Search)
			row.Search = row.Search[:len(row.Search)-size]
		}
	}
	return []Row{row}, nil
}

type exchange struct {
	ID           uint64 `json:"id"`
	ConnectionID uint64 `json:"connectionId"`
	Ts           int64  `json:"ts"`
	Method       string `json:"method"`
	Host         string `json:"host"`
	Path         string `json:"path"`
	Status       int    `json:"status"`
	BytesUp      uint64 `json:"bytesUp"`
	BytesDown    uint64 `json:"bytesDown"`
	DurationMs   uint64 `json:"durationMs"`
	RuleID       string `json:"ruleId"`
	Decision     string `json:"decision"`
	Reason       string `json:"reason"`
	CaptureKey   uint64 `json:"captureKey"`
}

func (m *Maker) exchange(helper string, e exchange, stored func(uint64) int64) []Row {
	var parts map[string]joined
	if e.CaptureKey != 0 && helper == Proxy {
		parts = m.join.take(e.CaptureKey)
	}
	blocked := e.Decision == "blocked"
	target := e.Method + " " + e.Host + e.Path
	row := Row{Ts: e.Ts, Kind: "net", Origin: "host.gateway", Trust: "host", Outcome: "ok"}
	if blocked {
		row.Kind, row.Outcome, row.Summary = "blocked", "blocked", target+" · blocked"
	} else {
		code := strconv.Itoa(e.Status)
		if e.Status == 0 {
			code = "no response"
		}
		row.Summary = target + " · " + code + " · " + byteText(e.BytesDown)
		if e.Status == 0 || e.Status >= 400 {
			row.Outcome = "error"
		}
	}
	row.Summary = cut(row.Summary, maxSummary)
	if e.DurationMs > 0 && e.DurationMs <= math.MaxInt64/1000 {
		if end := e.Ts + int64(e.DurationMs)*1000; end >= e.Ts {
			row.EndTs = &end
		}
	}
	row.Attrs = map[string]any{
		"protocol": "http", "method": e.Method, "status": e.Status,
		"bytesUp": count(e.BytesUp), "bytesDown": count(e.BytesDown),
		"durationMs": count(e.DurationMs), "connectionId": stored(e.ConnectionID),
		"exchangeId": stored(e.ID), "decision": e.Decision,
	}
	put(row.Attrs, "host", e.Host, maxAttrHost)
	put(row.Attrs, "path", e.Path, maxAttrPath)
	if e.RuleID != "" {
		row.Attrs["ruleId"] = e.RuleID
	}
	if e.Reason != "" {
		put(row.Attrs, "reason", e.Reason, maxAttrReason)
	}

	var rows, losses []Row
	end := e.Ts
	if row.EndTs != nil {
		end = *row.EndTs
	}
	for _, part := range partNames {
		j, ok := parts[part.wire]
		if !ok {
			continue
		}
		row.Blobs = append(row.Blobs, j.blob(part.name))
		if j.cut && strings.HasSuffix(part.name, "Body") {
			row.Attrs[part.name+"Cut"] = 1
		}
		if j.loss != "" {
			losses = append(losses, lossRow("Capture lost: "+j.loss, "capture", 1, e.Ts, end, e.Ts, max(end, e.Ts), j.loss))
		}
	}
	slices.SortFunc(row.Blobs, func(a, b record.Blob) int { return strings.Compare(a.Part, b.Part) })
	if id := stored(e.ID); !m.exchanges[id] {
		m.exchanges[id] = true
		rows = append(rows, row)
	}
	// A part that is not whole is a loss event, also for a repeated record that brings it.
	return append(rows, losses...)
}

type connection struct {
	ID         uint64 `json:"id"`
	StartTs    int64  `json:"startTs"`
	EndTs      int64  `json:"endTs"`
	Protocol   string `json:"protocol"`
	Visibility string `json:"visibility"`
	Name       string `json:"name"`
	Address    string `json:"address"`
	Port       int    `json:"port"`
	BytesUp    uint64 `json:"bytesUp"`
	BytesDown  uint64 `json:"bytesDown"`
	Status     string `json:"status"`
	RuleID     string `json:"ruleId"`
	Reason     string `json:"reason"`
}

// connectionRows gives the event of a connection, or nothing when its exchanges tell the story.
func connectionRows(c connection, id int64) []Row {
	refused := c.Visibility == "blocked" || c.Visibility == "dropped" || c.Status == "blocked" || c.Status == "refused"
	failed := refused || c.Status != "completed"
	host := c.Name
	if host == "" {
		host = c.Address
	}
	target := host
	if c.Port != 0 {
		target += ":" + strconv.Itoa(c.Port)
	}
	row := Row{Ts: c.StartTs, Origin: "host.gateway", Trust: "host", Outcome: "ok"}
	switch {
	case c.Protocol == "dns":
		row.Kind, row.Summary = "dns", "DNS "+host
		if failed {
			row.Summary += " · " + c.Status
		}
	case refused:
		row.Kind, row.Summary = "blocked", "Blocked "+c.Protocol+" "+target+" · "+c.Status
	case failed:
		if c.Visibility == "inspected" && c.BytesDown > 0 {
			return nil
		}
		row.Kind, row.Summary = "net", c.Protocol+" "+target+" · "+strings.ReplaceAll(c.Status, "-", " ")
	case c.Visibility == "metadata-only":
		row.Kind, row.Summary = "net", strings.ToUpper(c.Protocol)+" "+target+" · "+byteText(c.BytesUp+c.BytesDown)
	default:
		return nil
	}
	row.Summary = cut(row.Summary, maxSummary)
	if refused {
		row.Outcome = "blocked"
	} else if failed {
		row.Outcome = "error"
	}
	if c.EndTs != 0 {
		row.EndTs = &c.EndTs
	}
	row.Attrs = map[string]any{
		"protocol": c.Protocol, "visibility": c.Visibility, "port": c.Port,
		"bytesUp": count(c.BytesUp), "bytesDown": count(c.BytesDown), "status": c.Status,
		"connectionId": id,
	}
	put(row.Attrs, "host", host, maxAttrHost)
	if c.Address != "" {
		row.Attrs["address"] = c.Address
	}
	if c.RuleID != "" {
		row.Attrs["ruleId"] = c.RuleID
	}
	if c.Reason != "" {
		put(row.Attrs, "reason", c.Reason, maxAttrReason)
	}
	return []Row{row}
}

type alert struct {
	Ts           int64  `json:"ts"`
	Kind         string `json:"kind"`
	Host         string `json:"host"`
	Slot         string `json:"slot"`
	ConnectionID uint64 `json:"connectionId"`
	ExchangeID   uint64 `json:"exchangeId"`
	Detail       string `json:"detail"`
}

func alertRow(helper string, a alert, stored func(uint64) int64) Row {
	attrs := map[string]any{"alert": a.Kind, "host": a.Host, "helper": "av-" + helper, "detail": a.Detail}
	if a.Slot != "" {
		attrs["slot"] = a.Slot
	}
	if a.ConnectionID != 0 {
		attrs["connectionId"] = stored(a.ConnectionID)
	}
	if a.ExchangeID != 0 {
		attrs["exchangeId"] = stored(a.ExchangeID)
	}
	return Row{
		Ts: a.Ts, Kind: "alert", Origin: "host.gateway", Trust: "host", Outcome: "blocked",
		Summary: cut("Network alert: "+a.Kind+" to "+a.Host+", blocked", maxSummary),
		Attrs:   attrs, Search: a.Detail,
	}
}

// cut keeps at most limit code points.
func cut(text string, limit int) string {
	n := 0
	for i := range text {
		if n == limit {
			return text[:i]
		}
		n++
	}
	return text
}

// put adds text cut to limit code points, and <key>Cut when it was cut.
func put(attrs map[string]any, key, text string, limit int) {
	attrs[key] = cut(text, limit)
	if len(cut(text, limit)) < len(text) {
		attrs[key+"Cut"] = true
	}
}

func count(n uint64) int64 { return int64(min(n, math.MaxInt64)) }

// byteText writes a size as "512 B" or "1.2 MB", in units of 1024.
func byteText(n uint64) string {
	if n < 1024 {
		return fmt.Sprintf("%d B", n)
	}
	units := []string{"KB", "MB", "GB", "TB"}
	value, unit := float64(n)/1024, 0
	for value >= 1024 && unit < len(units)-1 {
		value /= 1024
		unit++
	}
	tenths := int64(math.Round(value * 10))
	return fmt.Sprintf("%d.%d %s", tenths/10, tenths%10, units[unit])
}
