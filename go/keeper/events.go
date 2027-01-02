package keeper

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/iRavenIO/aviary/gateway/pod"
	"github.com/iRavenIO/aviary/go/core/intake"
	"github.com/iRavenIO/aviary/go/record"
	"github.com/iRavenIO/aviary/go/run"
)

// The words of the record contract that this keeper writes (docs/record-contract.md, section 4.1). What a
// helper saw has the origin host.gateway, what the keeper did itself host.vm, and what only the guest program
// said the trust guest.
const (
	fromGateway = "host.gateway"
	fromKeeper  = "host.vm"
	fromGuest   = "guest.sensor"

	trustHost  = "host"
	trustGuest = "guest"
	trustAgent = "agent"

	outcomeOK      = "ok"
	outcomeError   = "error"
	outcomeBlocked = "blocked"
)

// The longest texts of a helper in a record, in characters. The program chooses them.
const (
	maxSummary = 200
	maxFailure = 512 // characters of the sentence that says why a run failed
	maxHost    = 256
	maxPath    = 1024
	maxReason  = 512
)

func micros(t time.Time) int64 { return t.UnixMicro() }

func actorOf(a *run.Actor) *record.Actor {
	if a == nil {
		return nil
	}
	return &record.Actor{Kind: a.Kind, ID: a.ID, VouchedBy: a.VouchedBy, VoucherID: a.VoucherID}
}

// savedOf gives the item for what the driver tells. Its markers are items of their own.
func savedOf(r run.Record) (saved, error) {
	actor := actorOf(r.Actor)
	if actor != nil {
		if err := actor.Check(); err != nil {
			return saved{}, err
		}
	}
	switch r.Attrs["marker"] {
	case "start":
		if actor == nil {
			return saved{}, errors.New("keeper: a run needs somebody who started it")
		}
		beat, _ := r.Attrs["heartbeatSeconds"].(int64)
		s := record.Start{HeartbeatSeconds: beat}
		switch p := r.Attrs["policy"].(type) {
		case string:
			s.NoPolicy = p == "none"
		case map[string]any:
			text := func(name string) string { return fmt.Sprint(p[name]) }
			s.Policy = &record.Policy{ID: text("id"), Version: text("version"), Source: text("source"), SHA384: text("sha384")}
		}
		return saved{Type: intake.ItemStart, Start: &s, Actor: actor}, nil
	case "heartbeat":
		return saved{Type: intake.ItemHeartbeat}, nil
	case "end":
		text, _ := r.Attrs["reason"].(string)
		reason := strings.ReplaceAll(text, "-", "_")
		code, _ := r.Attrs["failure"].(string)
		why, _ := r.Attrs["failureText"].(string)
		return saved{Type: intake.ItemEnd, End: &record.End{
			Failure: code, FailureText: first(why, maxFailure),
			State: fmt.Sprint(r.Attrs["state"]), Reason: reason, Actor: actor, Summary: r.Summary,
		}}, nil
	}
	s, err := event(fromKeeper, trustHost, r.Kind, r.Outcome, r.Summary, r.Time, r.Attrs)
	s.Actor = actor
	return s, err
}

func event(origin, trust, kind, outcome, summary string, at time.Time, attrs map[string]any) (saved, error) {
	e := &savedEvent{Kind: kind, Origin: origin, Trust: trust, Outcome: cmp.Or(outcome, outcomeOK), Summary: first(summary, maxSummary), Ts: micros(at)}
	var err error
	if len(attrs) > 0 {
		e.Attrs, err = json.Marshal(attrs)
	}
	return saved{Type: intake.ItemEvent, Event: e}, err
}

// first gives the first n characters of s.
func first(s string, n int) string {
	for i := range s {
		if n == 0 {
			return s[:i]
		}
		n--
	}
	return s
}

func put(attrs map[string]any, key, text string, limit int) {
	cut := first(text, limit)
	attrs[key] = cut
	if len(cut) < len(text) {
		attrs[key+"Cut"] = true
	}
}

func putSome(attrs map[string]any, key, text string) {
	if text != "" {
		attrs[key] = text
	}
}

var helperCodes = map[string]uint64{"netstack": 1, "proxy": 2, "injector": 3}

// idOf makes one row of numbers out of those that each helper counts for itself, as the Mac does.
func idOf(helper string, id uint64) uint64 { return id<<2 | helperCodes[helper] }

// helperEvent gives the record of what a helper reports, in the form in which the Mac records the same
// (daemon/aviaryd/Gateway/RecordSink.swift). False: it makes no record.
func helperEvent(helper string, m pod.Message) (saved, bool, error) {
	var s saved
	var err error
	switch m := m.(type) {
	case pod.Connection:
		var ok bool
		if s, ok, err = connectionEvent(helper, m); !ok {
			return s, false, err
		}
	case pod.Exchange:
		s, err = exchangeEvent(helper, m)
	case pod.Alert:
		attrs := map[string]any{"alert": m.Kind, "host": m.Host, "helper": "av-" + helper, "detail": m.Detail}
		putSome(attrs, "slot", m.Slot)
		if m.ConnectionID != 0 {
			attrs["connectionId"] = idOf(helper, m.ConnectionID)
		}
		if m.ExchangeID != 0 {
			attrs["exchangeId"] = idOf(helper, m.ExchangeID)
		}
		s, err = event(fromGateway, trustHost, "alert", outcomeBlocked,
			"Network alert: "+m.Kind+" to "+m.Host+", blocked", time.UnixMicro(m.Ts), attrs)
	case pod.Event:
		s, err = modelEvent(m)
	default:
		// The bodies of requests and answers, and the notes on SSH and cookies, make no record on a Mac either.
		return s, false, nil
	}
	return s, true, err
}

func connectionEvent(helper string, c pod.Connection) (saved, bool, error) {
	refused := c.Visibility == "blocked" || c.Visibility == "dropped" || c.Status == "blocked" || c.Status == "refused"
	failed := refused || c.Status != "completed"
	host := c.Name
	if host == "" {
		host = c.Address
	}
	target := host
	if c.Port != 0 {
		target = fmt.Sprintf("%s:%d", host, c.Port)
	}
	kind, outcome := "net", outcomeOK
	var summary string
	switch {
	case c.Protocol == "dns":
		kind, summary = "dns", "DNS "+host
		if failed {
			summary += " · " + c.Status
		}
	case refused:
		kind, summary = "blocked", fmt.Sprintf("Blocked %s %s · %s", c.Protocol, target, c.Status)
	case failed:
		if c.Visibility == "inspected" && c.BytesDown > 0 {
			return saved{}, false, nil // its exchanges tell it
		}
		summary = fmt.Sprintf("%s %s · %s", c.Protocol, target, strings.ReplaceAll(c.Status, "-", " "))
	case c.Visibility == "metadata-only":
		summary = fmt.Sprintf("%s %s · %s", strings.ToUpper(c.Protocol), target, sizeText(c.BytesUp+c.BytesDown))
	default:
		return saved{}, false, nil
	}
	if refused {
		outcome = outcomeBlocked
	} else if failed {
		outcome = outcomeError
	}
	attrs := map[string]any{
		"protocol": c.Protocol, "visibility": c.Visibility, "port": c.Port, "bytesUp": c.BytesUp, "bytesDown": c.BytesDown,
		"status": c.Status, "connectionId": idOf(helper, c.ID),
	}
	put(attrs, "host", host, maxHost)
	putSome(attrs, "address", c.Address)
	putSome(attrs, "ruleId", c.RuleID)
	if c.Reason != "" {
		put(attrs, "reason", c.Reason, maxReason)
	}
	s, err := event(fromGateway, trustHost, kind, outcome, summary, time.UnixMicro(c.StartTs), attrs)
	if c.EndTs != 0 {
		s.Event.EndTs = &c.EndTs
	}
	return s, true, err
}

func exchangeEvent(helper string, e pod.Exchange) (saved, error) {
	kind, outcome, summary := "net", outcomeOK, e.Method+" "+e.Host+e.Path
	if e.Decision == "blocked" {
		kind, outcome = "blocked", outcomeBlocked
		summary += " · blocked"
	} else {
		answer := "no response"
		if e.Status != 0 {
			answer = fmt.Sprint(e.Status)
		}
		if e.Status == 0 || e.Status >= 400 {
			outcome = outcomeError
		}
		summary += " · " + answer + " · " + sizeText(e.BytesDown)
	}
	attrs := map[string]any{
		"protocol": "http", "method": e.Method, "status": e.Status, "bytesUp": e.BytesUp, "bytesDown": e.BytesDown,
		"durationMs": e.DurationMs, "connectionId": idOf(helper, e.ConnectionID), "exchangeId": idOf(helper, e.ID),
		"decision": e.Decision,
	}
	put(attrs, "host", e.Host, maxHost)
	put(attrs, "path", e.Path, maxPath)
	putSome(attrs, "ruleId", e.RuleID)
	if e.Reason != "" {
		put(attrs, "reason", e.Reason, maxReason)
	}
	s, err := event(fromGateway, trustHost, kind, outcome, summary, time.UnixMicro(e.Ts), attrs)
	if e.DurationMs > 0 && e.DurationMs < math.MaxInt64/2000 {
		end := e.Ts + int64(e.DurationMs)*1000
		s.Event.EndTs = &end
	}
	return s, err
}

// modelEvent is a step of a conversation with a model that av-proxy read. The program wrote a request, so that
// has the trust agent. The text itself is a body, and bodies are not sent yet.
func modelEvent(e pod.Event) (saved, error) {
	b, err := json.Marshal(e)
	if err != nil {
		return saved{}, err
	}
	var parts struct {
		Attrs      map[string]any `json:"attrs"`
		MCPServers []any          `json:"mcpServers"`
	}
	if err := json.Unmarshal(b, &parts); err != nil {
		return saved{}, err
	}
	attrs := parts.Attrs
	if attrs == nil {
		attrs = map[string]any{}
	}
	delete(attrs, "mcpServers") // only the checked list of the message may fill it
	if len(parts.MCPServers) > 0 {
		attrs["mcpServers"] = parts.MCPServers
	}
	attrs["origin"] = e.Origin
	if e.TextCut {
		attrs["textCut"] = 1
	}
	trust := trustHost
	if e.Origin == "request" {
		trust = trustAgent
	}
	s, err := event(fromGateway, trust, e.Kind, e.Status, e.Summary, time.UnixMicro(e.Ts), attrs)
	if e.ToolUseID != "" {
		s.Event.ToolUseID = &e.ToolUseID
	}
	return s, err
}

// sizeText is a size as the Mac writes it: "512 B", "1.2 MB".
func sizeText(n uint64) string {
	if n < 1024 {
		return fmt.Sprintf("%d B", n)
	}
	units := []string{"KB", "MB", "GB", "TB"}
	f, u := float64(n)/1024, 0
	for f >= 1024 && u < len(units)-1 {
		f, u = f/1024, u+1
	}
	return fmt.Sprintf("%.1f %s", math.Round(f*10)/10, units[u])
}
