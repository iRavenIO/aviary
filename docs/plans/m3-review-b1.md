Summary: 0 High, 2 Medium, 8 Low

# M3 review B1: netstack, dnsgate, av-netstack, httpcanon

Scope: `gateway/internal/netstack/` (with `handoff/`), `gateway/internal/dnsgate/`,
`gateway/cmd/av-netstack/`, `gateway/internal/httpcanon/`, uncommitted work on top of 581cd9c.

No path was found by which guest traffic reaches the real network, the Mac or another run
without the hand-off to av-proxy. The name table and the proxy use the same name check
(`policy.CanonicalHost`), and the path checks in httpcanon use `policy.CanonicalPath`.

## B1-1 HTTP/2 upload buffers are outside the memory budget

- Severity: Medium
- Where: `gateway/internal/httpcanon/limits.go:52-54`, used in `h2.go:42-43`
- What is wrong: each HTTP/2 connection may buffer 4 MiB of upload data (1 MiB per stream).
  The netstack allows 512 connections. A guest can open 512 HTTP/2 connections, send bodies
  and never let the upstream drain them. av-proxy can then hold about 2 GiB. `MaxBufferBytes`
  (64 MiB) covers only the netstack, so nothing named stops this.
- Failing case: worked out from the limits; no test was run.
- Smallest fix: lower the per-connection window (for example 256 KiB), or add one global
  upload budget in av-proxy and stop granting window updates when it is spent.

## B1-2 WebSocket frame buffer is allocated before the data arrives

- Severity: Medium
- Where: `gateway/internal/httpcanon/websocket.go:267`
- What is wrong: `readFrame` allocates the full declared payload (up to 1 MiB) as soon as it
  has the header, then waits for the bytes. A guest sends a 14-byte header per frame on 512
  connections and stops. av-proxy then holds 512 MiB for 14 bytes per connection. A hostile
  upstream can do the same on the other direction.
- Failing case: worked out from the code; no test was run.
- Smallest fix: read the payload with `io.CopyN` into a growing buffer, or in fixed chunks,
  so memory follows the bytes received.

## B1-3 Full name table: queries are dropped with no record

- Severity: Low
- Where: `gateway/internal/dnsgate/dnsgate.go:257-259`, `gateway/internal/netstack/gateway.go:356-359`
- What is wrong: after 8192 distinct names (about 80 s at 100 queries a second) every A query
  for a new name gets no reply. G4 says every A query gets an answer. The drop is only counted;
  no DNS record is written, so the run log does not show which names failed. The guest only
  hurts itself, but it looks like a network fault.
- Failing case: worked out from the code; no test was run.
- Smallest fix: answer SERVFAIL (or REFUSED) when the table is full and write a DNS record
  with a reason such as `name-table-full`.

## B1-4 NXDOMAIN for names the checker refuses

- Severity: Low
- Where: `gateway/internal/dnsgate/dnsgate.go:250-254`
- What is wrong: names with an underscore (for example `_dmarc.example.com`), a numeric last
  label, an IP-literal name, or `localhost` get NXDOMAIN. This matches "names the proxy could
  never match", so G4 still holds for real traffic. But NXDOMAIN is cached negatively by the
  guest resolver and tells software the name does not exist, which is not true.
- Failing case: worked out from the code; no test was run.
- Smallest fix: answer REFUSED for names that are valid DNS but not usable by the proxy, and
  keep NXDOMAIN for malformed names. Record the choice in the plan rulings.

## B1-5 Blocked-connection records are not rate limited

- Severity: Low
- Where: `gateway/internal/netstack/gateway.go:248-251`
- What is wrong: every refused SYN writes one record. A SYN flood to blocked ports fills the
  1024-entry record queue, and then DNS and connection records for real traffic are lost
  (only the overflow counter moves). A guest can hide its own allowed traffic from the log.
- Failing case: worked out from the code; no test was run.
- Smallest fix: pass blocked records through a token bucket, and fold the rest into a
  counter per reason.

## B1-6 Concurrent UDP DNS queries from one socket lose replies

- Severity: Low
- Where: `gateway/internal/netstack/gateway.go:369-377`
- What is wrong: each reply makes a UDP endpoint bound to the query's 4-tuple. A second query
  from the same source port while the first reply is still being sent fails `CreateEndpoint`.
  That reply is lost and counted as `dns-flow-limit`, which is the wrong reason. Resolvers that
  send A and AAAA from one socket at once can hit this.
- Failing case: worked out from the code; no test was run.
- Smallest fix: write the reply on one shared UDP endpoint bound to the gateway address, or
  retry once, and count the failure under its own kind.

## B1-7 One failed hand-off send stops all later streams

- Severity: Low
- Where: `gateway/internal/netstack/handoff/handoff.go:188-196`
- What is wrong: any send error marks the channel broken for the rest of the run. Every later
  stream is reset with only a counter and no connection record, so the log does not show what
  the guest tried. This fails closed, which is safe, but a short error (for example one
  `ENOBUFS`) ends the run's network silently.
- Failing case: worked out from the code; no test was run.
- Smallest fix: treat only `EPIPE` and `ECONNRESET` as broken, and write a connection record
  with reason `handoff-down` for streams refused after that.

## B1-8 WriteRequest sends a declared length before it knows the body exists

- Severity: Low
- Where: `gateway/internal/httpcanon/write.go:60-127`
- What is wrong: the head, with `content-length`, is flushed before the body is read. If the
  body is short (an HTTP/2 stream with `content-length` and END_STREAM but no DATA, or a cut
  HTTP/1.1 body), it returns `ReasonTruncated` after the upstream already expects more bytes.
  If a caller ever reuses that upstream connection, the next request is read as body: a desync.
- Failing case: worked out from the code; no test was run. Whether av-proxy reuses upstream
  connections was not checked.
- Smallest fix: state in the doc comment that any error after the head poisons the upstream
  connection and the caller must close it, and add a test in the proxy that it does.

## B1-9 Any ICMP type to the gateway passes the filter

- Severity: Low
- Where: `gateway/internal/netstack/frame.go:143-146`
- What is wrong: the comment says the gateway answers echo, but the filter passes every ICMP
  type to the gateway (redirect, timestamp, errors that quote other packets). The stack then
  parses them. No harm was found, but the attack surface is larger than needed.
- Failing case: worked out from the code; no test was run.
- Smallest fix: pass only ICMP echo request (type 8, code 0) and count the rest as `KindICMP`.

## B1-10 HTTP/2 server has no idle or read timeouts

- Severity: Low
- Where: `gateway/internal/httpcanon/h2.go:30-48`
- What is wrong: `newHTTP2Server` sets no `IdleTimeout`, `ReadTimeout` or
  `ReadHeaderTimeout`. A guest can hold an HTTP/2 connection with open streams and no data for
  ever. Each one keeps a connection slot and its buffers (see B1-1).
- Failing case: worked out from the code; no test was run. The proxy's own idle layer may
  cover this; not checked.
- Smallest fix: set `IdleTimeout` and `ReadHeaderTimeout` to the H1 values, and
  `HTTP2Config.PingTimeout`/`SendPingTimeout`.

## Not checked

- Behaviour on a real VM and with the real vfkit link; all checks were by reading code.
- A suspected leak of gVisor TCP endpoints after the pipe ends (guest half-closes and never
  reads) was tested in a temporary copy of `gateway`. The test did not show it: the stack held
  no endpoints after the slots were released. It is not listed as a finding.
- gvisor-tap-vsock `txBuf` retries on `ENOBUFS` in a busy loop; whether a stalled VM side can
  make av-netstack spin the CPU was not tested.
- How av-proxy, the injector and the model checker use httpcanon errors (other reviewer).
- `start.Mode` is read but not used in av-netstack; direct-address handling is left to the
  proxy. Whether the proxy refuses direct addresses in allowlist mode was not checked.
- aviaryd's handling of the record stream and its own limits.
