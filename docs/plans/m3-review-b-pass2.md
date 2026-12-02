Summary: B1-1 partly closed, B1-2 closed, B2-1 closed, B2-2 closed. New: 0 High, 0 Medium
(the Medium left is the open part of B1-1). Sandbox profiles: no rule wider than the intent.

# M3 review B, second pass

Scope: the fixes for B1-1, B1-2, B2-1 and B2-2 (ruling G20, `docs/plans/m3-plan.md:39`), and a
first read of the four sandbox profiles. Read-only. Run: `go test` of httpcanon, modelcheck,
proxy and inject (all pass); `TestAllocationBounded` and `TestStreamMatchesReference` with
`-v`; `FuzzCheck` for 60 s (5.8 million inputs, no difference between the new checker and the
reference). One throwaway sandbox probe in `/tmp` (deleted). Output is in `.build/pass2-*.txt`.

## B1-1 HTTP/2 upload buffers: partly closed

- Closed for upload data. The stream window is 32 KiB and the connection window 64 KiB
  (`gateway/internal/httpcanon/limits.go:55`, `:61`), passed to the server at
  `h2.go:52-53`. Go keeps a connection value of at least 65,535, so 65,536 is used as set
  (Go `net/http/internal/http2/config.go:55`). Worst case 512 x 64 KiB = 32 MiB
  (`limits.go:72`). The receive buffer fills only as DATA frames arrive.
  `bounds_test.go:47` shows flow control holding the guest.
- Still open, same class: decoded header lists. Each HTTP/2 stream may carry a header list of
  64 KiB (`h2.go:33`, `MaxHeaderBytes: H2MaxHeaderListBytes`; Go adds 320 bytes). The guest
  may open 100 streams per connection (`limits.go:44`) on 512 connections. A stream whose
  handler waits keeps its headers: for example a request on a schema rule with
  `content-length: 1` and no DATA frame takes 2 bytes of body budget (`budget.go:172-177`)
  and then waits in `readBudgeted` for as long as the guest answers PINGs. 51,200 streams x
  64 KiB is about 3.2 GiB in av-proxy, plus one goroutine per stream. The guest must send
  those bytes, as in the original B1-1. Worked out from the code; not run.
- Smallest fix: one run-wide cap on HTTP/2 requests in flight in av-proxy (a semaphore the
  HTTP/2 handler takes before anything else, for example 512, the same as `MaxStreams`;
  answer 503 when it is full). Or lower `H2MaxConcurrentStreams` to 16 and the HTTP/2 header
  list to 16 KiB (512 x 16 x 16 KiB = 128 MiB).

## B1-2 WebSocket frame buffer: closed

- `readPayload` (`gateway/internal/httpcanon/websocket.go:283-293`) reads in steps of at
  most 16 KiB (`limits.go:95`) and grows the buffer only after the bytes before it have
  arrived. A frame header that announces 1 MiB and stops now costs at most 16 KiB.
  `bounds_test.go:210` and `:231` cover it.
- Note, not counted: G20 says WebSocket buffers come under "one named memory budget". They do
  not; they follow the bytes received. With real data the worst case is about one frame
  (1 MiB, `limits.go:90`) per connection and direction, so about 0.5 to 1 GiB per process
  if the guest or an upstream sends that much. Either fix the wording of G20 or lower
  `WebSocketMaxFramePayload`.

## B2-1 Model API checker and buffered bodies: closed

- Checker. Request bodies no longer build a tree: `CheckBody` (`gateway/internal/modelcheck/
  stream.go:30-56`) walks the body once with the lexer (`json.go:63-78`). The `value` tree
  is used only for schema files (`json.go:553-556`). Measured: 32 MiB bodies of one string,
  of 100,000-item arrays and of many small objects allocate about 2.5 KB each.
- Same refusals as the old checker. Checked by reading and by the fuzz run above:
  - duplicate keys are compared after decoding, so `"a"` and `"a"` collide
    (`json.go:253-279`); a NUL in a key is refused (`json.go:274`);
  - an unknown or server-side top-level field is denied (`stream.go:169-176`);
  - nested blocks are checked against the message block list at every depth
    (`stream.go:351-389`, `:327-342`), file keys and file sources likewise;
  - depth over 64 is refused (`json.go:174-180`); data after the value is refused
    (`stream.go:39-43`); invalid UTF-8 and lone surrogates are refused.
  - An escaped `type` is kept to its first 128 bytes (`stream.go:15`). Every name it is
    compared with is at most 72 bytes (`schema.go:33`, `check.go:221-228`), so a cut value
    can never equal an allowed name.
- Body budget (`gateway/internal/proxy/budget.go:163-215`). Every buffer takes budget before
  it is made. Waits end at `BodyBudgetWait` (`budget.go:164`, `:177`, `:192`), so two
  bodies that each hold part of the budget and wait for more end in 503 after 10 s; there is
  no lasting deadlock. Every path gives the budget back (`exchange.go:175` defer, `:244-248`,
  `:373`). `release` cannot run twice for one body (`exchange.go:68-72`).
- Accepted, not counted: a declared length up to 32 MiB takes its budget at once
  (`budget.go:172-181`), and the read has no deadline apart from the stream's idle rule. Two
  such requests with no body hold the whole 64 MiB for as long as the guest keeps the stream
  alive. The budget is per run, so this only blocks the run's own model API calls.

## B2-2 Real secret back to av-proxy: closed (what is left is Low)

- Compression. A request that carries a secret has its `accept-encoding` replaced with
  `identity` (`gateway/internal/inject/exchange.go:103-118`). A compressed answer to it is
  refused (`:220-227`). Transfer codings other than `chunked` are refused by httpcanon
  (`gateway/internal/httpcanon/response.go:89-110`), and compressed WebSocket frames
  (reserved bit set) are refused (`websocket.go:214-216`).
- Masking. The body reader holds back only a possible start of a form and masks across reads
  (`mask.go:329-371`). The frame masker keeps the last bytes of earlier frames, so a secret
  split over frames is masked in the frames that follow (`mask.go:384-395`). A start of 8 or
  more bytes is masked even when other bytes follow it (`mask.go:243-248`). Percent, JSON
  and base64 forms are added (`mask.go:117-137`). Tests: `mask_test.go:71`, `:93`, `:186`,
  `:340`.
- What is left, and why it is Low:
  - A start of a secret of 1 to 7 bytes passes: at the end of a body, before other bytes,
    or at the end of a WebSocket frame. That is at most 7 bytes, and for common keys it is
    the public prefix (`sk-ant-`, `ghp_`). It is not enough to rebuild the secret.
  - A server that changes the secret another way. The secret goes only to the slot's own
    host over verified https, so that host must do the transforming.
  - The guest may send `range` on a swapped request. A slot host that reflects the secret
    on a page that honours ranges could return the secret without its first bytes, which
    is not masked. This needs reflection and range support on the slot's own host. Smallest
    fix: drop `range` and `if-range` from a swapped request, next to `accept-encoding`.
  - G20 says a compressed answer is refused "on a credential rule". The code refuses it only
    when the request was swapped (`exchange.go:220`). A request without the secret cannot
    carry it, so only a server that stored the secret could send it back. Align the
    wording of G20 or drop `swapped &&`.

## Sandbox profiles (first read)

No High or Medium. No rule is wider than the stated intent.

- The shared base is the same text in all four files. All four start from `(deny default)`.
  Reads allowed: the helper file, `/` itself (names only), `/usr/lib`, the dyld folders,
  `/dev/null`, `/dev/urandom`, and named sysctls. No read of the home folder, of
  `/Library/Keychains` or `~/Library/Keychains`, and no Mach service except trustd.
- `netstack.sb` and `proxy.sb`: no network, no file write, no fork. `proxy.sb` adds a
  read-only `RULES_DIR` (`proxy.sb:65`).
- `injector.sb`: outbound TCP to any address (`injector.sb:69`), the mDNSResponder socket,
  trustd, the helper folder itself, and the public certificate folders under
  `/System/Library`. No bind, no inbound, no write, no fork.
- `imagebuilder.sb`: read and write below `WORK_DIR` and `OUTPUT_DIR`, read below
  `INPUTS_DIR`, outbound TCP to port 443 only, the same name and trust rules.
- Probe: macOS 27.2 refuses a hard link from a writable folder to a file outside it, so
  write access to `WORK_DIR` gives no read of other files.
- Note, not counted: `(remote tcp "*:*")` in `injector.sb` also allows loopback. The address
  guard refuses it, but the sandbox does not. For defence in depth add
  `(deny network-outbound (remote tcp "localhost:*"))` after the allow, and the same in
  `imagebuilder.sb`.
