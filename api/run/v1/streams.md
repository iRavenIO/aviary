# The streams of the run API

OpenAPI describes a request and an answer. Two things here are more than that: the two-way stream of a
terminal or an exec, and the events of a run. This text is as binding as [`openapi.yaml`](openapi.yaml).
Status: `v1alpha1`, a preview. A later trial may change what carries the frames, not the frames.

## 1. The stream of a terminal or an exec

Calls: `attachTerminal`, `attachExec`. One WebSocket (RFC 6455) for each stream, with the subprotocol
`aviary.stream.v1alpha1`. A server that is not offered this name answers `invalid_request` and does not
upgrade. An error before the upgrade is an ordinary answer with the error form.

### 1.1 Form of a frame

One binary message is one frame. A text message is a fault. A message may be split as RFC 6455 allows; it
has at most 65,536 bytes when it is whole. There is no compression.

| Byte | Content |
|---|---|
| 0 | The type |
| from 1 | What the type says |

Numbers are unsigned and big-endian: `u8`, `u16`, `u64`. A position is a `u64` that counts the bytes of one
direction of one exec from 0. It never starts again, also not for another client.

Streams have numbers: 0 is the input, 1 the output, 2 the error output. A terminal has only 0 and 1.

### 1.2 Frames from the client

| Type | Name | Rest of the frame | Meaning |
|---|---|---|---|
| `0x01` | `input` | `u64` position, then 1 or more bytes | Input for the program. The position is the count this client knows from `attached` and `accept`, plus what it has sent since |
| `0x02` | `input_end` | `u64` position | No more input. The program sees the end of its input. Refused for a terminal; there, send the byte `0x04` as input |
| `0x03` | `resize` | `u16` columns, `u16` rows, each 1 to 1000 | The new size of the terminal. The last one to send it wins. Refused without a terminal |
| `0x04` | `allow` | `u8` stream (1 or 2), `u64` position | The client can take the output up to this position, not including it |

### 1.3 Frames from the server

| Type | Name | Rest of the frame | Meaning |
|---|---|---|---|
| `0x81` | `attached` | JSON, schema `AttachedFrame` | Always first, once |
| `0x82` | `output` | `u64` position, then 1 or more bytes | Bytes of the output |
| `0x83` | `error_output` | `u64` position, then 1 or more bytes | Bytes of the error output |
| `0x84` | `gap` | `u8` stream, `u64` from, `u64` to | These bytes are no longer kept. The next frame of this stream begins at `to` |
| `0x85` | `accept` | `u64` position | The input before this position was given to the program. The client may send up to 262,144 bytes beyond it |
| `0x86` | `end` | `u8` stream, `u64` position | This output is complete and has this many bytes |
| `0x87` | `exit` | JSON, schema `ExecEnd` | How the exec ended. After every `end` |
| `0x88` | `error` | JSON, schema `Error` | Why the server closes the stream, or why it did not take the last input |

### 1.4 The order

1. The server sends `attached`. `stdout_position` and `stderr_position` there are where its output will
   begin. When that is behind what the client asked for, a `gap` follows.
2. The client sends `allow` for each output. Until then the server sends no output. This is the only flow
   control: a client that wants to go on sends a higher `allow`. A lower one is a fault.
3. `input`, `resize`, `output` and `error_output` come in any order. The order between output and error
   output is that of arrival at the keeper and says nothing certain about the program.
4. When the program is over: the rest of the output, `end` for each output, `exit`, and the server closes
   with the code 1000.

A client that receives a position other than the one it expects, without a `gap`, has met a fault. It
closes and attaches again.

### 1.5 Several clients

Every client has its own `allow` and sees all the output. The input of all goes to the program in the order
in which it reaches the keeper. Input positions count for all together. So an `input` whose position is
lower than what was accepted is a repeat only when the same client sent those bytes. The rules:

- The server keeps, for each connection, where its own input goes. The first `input` of a connection may have
  any position from the `stdin_position` of its `attached` frame on; it is then counted on from there.
- After a lost connection a client attaches again and compares `stdin_position` with what it had sent. If
  it was the only one to write, it sends the rest. If others wrote as well, it cannot know, and it does
  not repeat input by itself.

### 1.6 A client that is slow, or gone

| Case | What happens |
|---|---|
| The client takes no output | Only it waits. The program and other clients go on. The keeper keeps the last `limits.output_buffer_bytes` of each output; what is older becomes a `gap` |
| The client closes, or the connection breaks | The program goes on. Its input stays open, so an exec that reads to the end of its input waits until somebody sends `input_end`, or for its time limit |
| No byte from the client for 60 seconds | The server sends a WebSocket ping. Without a pong in 30 seconds it closes |
| The client asks for output behind the end | `position_out_of_range` before the upgrade |

Closing the stream never ends the program. To end it, send a signal or stop the run. The gap is in the stream
only: the size and the digest in the log are over all bytes.

### 1.7 When the server ends a stream early

It sends `error` and then closes.

| `code` in `error` | Close code | Cause |
|---|---|---|
| `invalid_request` | 1008 | A frame that breaks this text |
| `invalid_access` | 1008 | The access is over or was taken back. A client that renewed it attaches again |
| `log_unavailable` | 1013 | The run is `cut_off`: the log cannot be written |
| `unavailable` | 1013 | The keeper lost the machine |
| `wrong_state` | stays open | Input to a stream that takes none (`input` = false in `attached`). Output goes on |

### 1.8 Bytes of the program

The keeper changes no byte. Terminal output can hold sequences that rename a window, write to the
clipboard or send text back as if a person had typed it. A client that shows it to a person filters it first
when `terminal_filter` is true. A client that only stores it does not. Text in `exit` and `error` is Aviary's.

### 1.9 An example, byte by byte

An exec of `sh -s`, attached for the first time, with the input `make test` and a line feed:

| From | Bytes | Meaning |
|---|---|---|
| server | `81` and `{"exec_id":"x1","terminal":false,"input":true,"terminal_filter":true,"stdin_position":0,"stdout_position":0,"stderr_position":0}` | `attached` |
| client | `04 01 00 00 00 00 00 10 00 00` | `allow`, output, up to 1,048,576 |
| client | `04 02 00 00 00 00 00 10 00 00` | `allow`, error output |
| client | `01 00 00 00 00 00 00 00 00 6d 61 6b 65 20 74 65 73 74 0a` | `input` at 0, 10 bytes |
| client | `02 00 00 00 00 00 00 00 0a` | `input_end` at 10 |
| server | `85 00 00 00 00 00 00 00 0a` | `accept` up to 10 |
| server | `82 00 00 00 00 00 00 00 00 6f 6b 0a` | `output` at 0: `ok` and a line feed |
| server | `86 01 00 00 00 00 00 00 00 03` | `end` of the output, 3 bytes |
| server | `86 02 00 00 00 00 00 00 00 00` | `end` of the error output, 0 bytes |
| server | `87` and `{"reason":"exited","exit_status":0,"stdout":{"bytes":3,"digest":"sha384:1b9ca5ca996f6891817137f12db2fbbbb78c5fab2da55fd939d821f17182a752d872c8bfe7b207bcc97117a82c605350"},"stderr":{"bytes":0}}` | `exit` |

## 2. The Mac line

Call: `openLine`, with the query `link`. One WebSocket for each connection, with the subprotocol `aviary.line.v1alpha1`. The
content of the binary messages, one after the other, is the stream of bytes of a connection between the Mac and the run. Where a
message ends means nothing. The bytes are TLS 1.3, which nobody on the way can read. Either end closes the connection when it is
done, and a close frame says no more than the end of the connection.

## 3. The events of a run

Call: `followEvents`. Server-sent events (the WHATWG form): UTF-8, lines that end with one line feed, an empty
line after each event.

| `event` | `id` | `data` | When |
|---|---|---|---|
| `record` | The `seq` | The stored bytes of the record, on one line | The core has stored it |
| `seal` | none | Base64 of the canonical bytes of a seal | The core sealed the run. It covers records that were sent before |
| `state` | none | JSON, schema `StateEvent` | First, once, and at each change of the run's state |
| `end` | none | `{}` | After the last record of an ended run and its seal. The server then closes |

- A stored record is canonical JSON, and that never holds a line feed or a carriage return. So one `data`
  line is the whole record, and its hash is the hash of the bytes after `data: `.
- `seq` has no holes. A client that sees one has met a fault and asks again with `after`.
- A record can come after the end marker. The core sends what is there when the client asks; for later
  ones a client asks again.
- `state` is a help for a screen. What counts for the log is the record.
- A line `: keep` every 15 seconds keeps the connection open. It means nothing.
- An error after the stream has begun closes it with no word. The client asks again and gets the error form.

Example:

```text
event: state
data: {"state":"running","since":"2026-12-24T10:00:10.000Z"}

id: 1
event: record
data: {"actor":{"id":"system:serviceaccount:ci:build", ... },"schema":"aviary-event/v1","seq":1, ... }

: keep
```

The records here are cut to fit the page; the server never cuts one.
