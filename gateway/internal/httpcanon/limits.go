// Package httpcanon reads HTTP requests from an untrusted stream into one
// canonical form, refuses every ambiguous request with a named reason, and
// writes the canonical request for the next hop, so what the injector reads
// is exactly what the proxy checked (spec 10.7, survey G8 to G10, amendment
// B11).
//
// The package is pure: it opens no connection and starts no process. The
// caller (av-proxy, and av-injector for its re-check) hands it streams.
// Every byte from the guest and every byte from an upstream server is
// untrusted.
package httpcanon

import "time"

// Limits. The specification gives none of these numbers; they are starting
// values (ruling G17, in the manner of ADR 0007). A line length counts its
// CR LF.
const (
	// MaxRequestLineBytes bounds the request line and the status line.
	MaxRequestLineBytes = 8 << 10
	// MaxHeaderLineBytes bounds one header line.
	MaxHeaderLineBytes = 8 << 10
	// MaxHeaderBlockBytes bounds the request or status line and all header
	// lines together, including the empty line that ends the block.
	MaxHeaderBlockBytes = 64 << 10
	// MaxHeaderCount bounds the number of header fields in one block.
	MaxHeaderCount = 100
	// MaxMethodBytes bounds the method token.
	MaxMethodBytes = 32
	// MaxChunkLineBytes bounds a chunk-size line. Chunk extensions are
	// refused, so the line holds only hex digits.
	MaxChunkLineBytes = 32
	// MaxChunkSizeDigits bounds the hex digits of a chunk size. Fifteen
	// digits keep the size below 2^60, so a sum never overflows int64.
	MaxChunkSizeDigits = 15
	// MaxTrailerBytes bounds the trailer block of a chunked body. Trailers
	// are read, checked and dropped.
	MaxTrailerBytes = 16 << 10
	// MaxInterimResponses bounds the 1xx answers skipped before the final
	// answer.
	MaxInterimResponses = 8

	// H2MaxConcurrentStreams is the stream limit advertised to the guest.
	// It is low because every open stream keeps its decoded header list
	// (review finding B1-1). The HTTP/2 server also runs at most this many
	// handlers per connection, and queues at most 4 times this many more
	// for streams the guest has already reset. Real clients open another
	// connection when they need more streams.
	H2MaxConcurrentStreams = 16
	// H2MaxFrameBytes is the largest frame payload accepted from the guest.
	// It is the protocol's smallest allowed value (RFC 9113, 6.5.2).
	H2MaxFrameBytes = 1 << 14
	// H2MaxHeaderListBytes bounds the decoded header list of one stream, as
	// HPACK counts it (each field's name and value plus 32 bytes); the
	// server adds 320 bytes. A model API request with a long set of
	// headers (credential, version, beta flags, client and platform
	// fields) takes about 2 to 4 KiB, so 16 KiB leaves room four times
	// over. It is below MaxHeaderBlockBytes of HTTP/1.1 because HTTP/2
	// lets one connection hold H2MaxConcurrentStreams header lists at once.
	H2MaxHeaderListBytes = 16 << 10
	// H2HeaderTableBytes bounds the HPACK dynamic tables in both directions.
	H2HeaderTableBytes = 4 << 10
	// H2MaxUploadBufferPerStream bounds the body bytes buffered for one
	// stream before flow control holds the guest back. It is the stream
	// window the guest is given (SETTINGS_INITIAL_WINDOW_SIZE).
	H2MaxUploadBufferPerStream = 32 << 10
	// H2MaxUploadBufferPerConnection bounds the body bytes buffered for all
	// streams of one connection together, however many of the
	// H2MaxConcurrentStreams are open. It is the connection window, and it
	// is the protocol's initial window rounded up to a power of two, the
	// smallest value the HTTP/2 server accepts.
	H2MaxUploadBufferPerConnection = 64 << 10
	// H2MaxConnections is the most HTTP/2 connections av-proxy can serve at
	// once: one per guest TCP connection, and the netstack allows 512
	// (netstack.MaxConnections, spec 6.3). It is repeated here because this
	// package imports no other part of the gateway.
	H2MaxConnections = 512
	// H2UploadBudgetBytes is the most upload data av-proxy buffers for all
	// HTTP/2 connections together: H2MaxConnections times
	// H2MaxUploadBufferPerConnection, 32 MiB. The server's receive buffer
	// is a list of small chunks taken as DATA frames arrive, so no buffer
	// grows before the data is there.
	H2UploadBudgetBytes = H2MaxConnections * H2MaxUploadBufferPerConnection
	// H2OpenHeaderBytes is the most decoded header data the HTTP/2 server
	// may hold for open streams of all connections together, before or
	// while their handlers run: H2MaxConnections times
	// H2MaxConcurrentStreams times H2MaxHeaderListBytes, 128 MiB (plus 320
	// bytes per stream of server slack, about 2.5 MiB). Streams the guest
	// has reset while their handlers still run are not open streams; av-proxy
	// bounds those with its own cap on HTTP/2 requests in flight (see
	// proxy.MaxH2Requests).
	H2OpenHeaderBytes = H2MaxConnections * H2MaxConcurrentStreams * H2MaxHeaderListBytes

	// H2IdleTimeout ends an HTTP/2 connection that has no open stream for
	// this long. It equals proxy.IdleTimeout.
	H2IdleTimeout = 10 * time.Minute
	// H2ReadHeaderTimeout bounds the read of a request head. It equals
	// proxy.HeaderReadTimeout, the HTTP/1.1 value.
	H2ReadHeaderTimeout = 30 * time.Second
	// H2ReadIdleTimeout is how long the server waits with no frame from the
	// guest before it sends a PING.
	H2ReadIdleTimeout = 30 * time.Second
	// H2PingTimeout ends the connection when the PING is not answered in
	// this time.
	H2PingTimeout = 15 * time.Second

	// WebSocketMaxFramePayload bounds the payload of one WebSocket frame,
	// in either direction. It equals the record blob size of spec 10.9 for
	// bodies that are not model API bodies.
	WebSocketMaxFramePayload = 1 << 20
	// WebSocketReadChunkBytes is the most a frame reader takes from the
	// stream in one step. The payload buffer grows only by what has
	// arrived, so a frame header that announces a large payload and then
	// stops costs at most this much.
	WebSocketReadChunkBytes = 16 << 10

	// StreamBufferBytes is the copy buffer for streamed bodies. A read of
	// any size is passed on and flushed at once; the buffer only bounds one
	// read.
	StreamBufferBytes = 32 << 10
)

// UnknownLength is the body length of a chunked or close-delimited body.
// It equals policy.UnknownBodyBytes.
const UnknownLength int64 = -1

// NoLimit turns off the total size limit of a chunked body (amendment B11:
// requests no rule matches have no size limit in open mode).
const NoLimit int64 = -1
