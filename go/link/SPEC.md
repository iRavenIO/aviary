# The wire of a link, version 1

This text is enough to write another end. The guest dials, and the keeper takes connections. Numbers are
big endian. "Fault" means: tell the peer `BYE` 1 and end the link for good. "Cut" means: close the
connection; the guest may dial again.

## 1. Connection and keys

- A link has two connections over TCP or another ordered way for bytes: lane 0 (Main) and lane 1 (Frames).
- TLS 1.3 only, group `SecP384r1MLKEM1024` only, ALPN `aviary-link/1`, no resumption and no early data.
- Both ends show exactly one certificate. The pin is the SHA-384 of its SubjectPublicKeyInfo in DER. Each
  end knows the pin of the other before the connection and refuses every other key. Names, dates, issuers
  and addresses are not read.
- Pins and private keys come from whoever makes the run, never over the link.
- A failed handshake, or bytes that TLS refuses, are a cut and never a fault, since a stranger on the
  network can cause them.

## 2. Frames

After TLS both directions are a row of frames. A frame is a head of 16 bytes and a payload:

| Bytes | Field |
|---|---|
| 0 | Type |
| 1 | Zero |
| 2 to 3 | Length of the payload, at most 16368 |
| 4 to 7 | Stream, or zero |
| 8 to 15 | Position |

| Type | Name | Stream | Position | Payload |
|---|---|---|---|---|
| 1 | HELLO | 0 | Last number received | 44 bytes, section 3 |
| 2 | BYE | 0 | 0 | Code, 4 bytes, section 6 |
| 3 | ACK | 0 | Last number received | None |
| 4 | PING | 0 | Any | None |
| 5 | PONG | 0 | That of the PING | None |
| 6 | STREAMS | 0 | Number | How many streams the receiver may open, 8 bytes |
| 7 | OPEN | Yes | Number | Class, 1 byte, and a label of 0 to 255 bytes |
| 8 | DATA | Yes | Number | 1 to 16368 bytes |
| 9 | WINDOW | Yes | Number | The position up to which the receiver may send, 8 bytes |
| 10 | FIN | Yes | Number | None |
| 11 | RESET | Yes | Number | Code of the program, 4 bytes |

A frame that differs from this table is a fault. So is a HELLO after the first frame.

Types 6 to 11 are numbered: in each direction of a lane the first is 1 and each next is one more. A number
that is not the next one is a fault. The sender keeps each numbered frame until an ACK or a HELLO confirms
it. An ACK confirms all up to its position. It is a fault if it goes back, or past the last frame that was
sent on this connection. The receiver confirms soon; one ACK may stand for many frames.

## 3. The start of a connection

The first frame each way is HELLO, the guest's first. Its payload:

| Bytes | Field |
|---|---|
| 0 | Lane |
| 1 to 3 | Zero |
| 4 to 11 | Attempt: grows with each connection the guest makes for this lane, from 1 |
| 12 to 27 | Name of the guest's end: random, not zero, the same for the whole link |
| 28 to 43 | Name of the keeper's end: random; zero from a guest that does not know it yet |

The keeper:

1. knows the guest by the name in the first HELLO on lane 0, and refuses lane 1 before that;
2. answers `BYE` 2 and closes, if the guest names another keeper or is another guest than before;
3. closes, if the attempt is not higher than the last of this lane;
4. otherwise cuts the older connection of this lane if there is one, and answers HELLO with the same lane,
   attempt and guest, its own name, and its last number received.

The guest checks that the answer repeats its values and names the keeper it knows. Only the guest dials.
It dials lane 0 first, and lane 1 when it knows the keeper's name.

## 4. After a break

- **Lane 0 goes on.** Each end takes the position in the peer's HELLO as a confirmation, and then sends every
  numbered frame that is not confirmed again: same bytes, same numbers, before any new one. A position
  below what was confirmed, or above what was sent, is a fault. Streams, windows and counts stay.
- **Lane 1 starts anew.** All its streams are over, for both ends. Numbers, streams and counts begin again,
  and both HELLOs have position 0.
- A lane that has no connection for too long ends the link with code 3.
- Nothing survives the end of a process. A new keeper answers `BYE` 2.

## 5. Streams

- The guest opens streams 1, 3, 5 and so on, the keeper 2, 4, 6 and so on, in this order and without a gap.
- STREAMS gives a count since the start of the lane, not a number of streams open now. It only grows, and
  2^31 - 1 is the most. Without it, none may be opened. An OPEN beyond it is a fault. An end raises it when a
  stream of its peer is over and its bytes were read.
- The class is 0 for control, 1 for interactive and 2 for bulk. The label is for the program.
- WINDOW gives a position in the bytes of a stream, counted from its start. It only grows. Without it, no
  DATA may be sent. DATA past it is a fault. Each end sends the first WINDOW right after the OPEN.
- FIN ends one direction. DATA or a second FIN after it is a fault.
- RESET ends both directions at once, and what was not read is lost.
- A stream is over after a RESET, or after a FIN each way. Frames that still come for a stream that is over
  are dropped. Frames for a stream that was never opened are a fault.

### Order

An end that has more to send than the connection takes picks the next frame in this order:

1. PONG, ACK and PING;
2. frames that a break made necessary to send again;
3. RESET, WINDOW and STREAMS;
4. streams of class 0;
5. streams of class 1, and after at most eight of their frames one of class 2.

Inside a class the streams take turns, a frame each. Once the unconfirmed frames of a lane reach a limit of
the sender (256 KiB if nothing else is set), it sends only 1 to 4, and once they reach 64 KiB more, only 1.
So a message of class 0 waits behind that limit and one frame at most, whatever else is waiting. Each
unconfirmed frame counts 64 bytes more than its size.

## 6. The end

BYE ends the link, and nothing follows it. The receiver closes the connection. The sender closes it after 2
seconds if the peer does not.

| Code | Meaning |
|---|---|
| 0 | The program closed the link |
| 1 | The receiver of this BYE broke this protocol |
| 2 | The link is not known here |
| 3 | A connection did not come back in time |

## 7. Deadlines

They are for each end to set. In brackets is what this library does if nothing else is set. A connection
is cut:

- when TLS and HELLO are not complete in time (10 s);
- when no whole frame came for the time of silence (15 s). An end sends PING after a third of it;
- when one write takes that long, or a frame stays unconfirmed that long.

The link ends when the first connection does not come (5 min), or a broken one does not come back (1 min;
for the guest of a run 20 s, or `resume_seconds` of `configure`, at most 10 min).
A keeper takes at most 16 connections in their handshake at one time.

## 8. Channels

Sections 1 to 7 carry any streams. This section says which streams the guest program and the keeper of a run
use, and what is on them. Its version is 1; `hello` names it. `channels.go` is the same in Go. What breaks this
section is a fault as in the sections before: the end that sees it ends the link, and does not guess.

### 8.1 The streams

| Label | Lane | Class | Opened by | Sent by | Content |
|---|---|---|---|---|---|
| `control` | 0 | 0 | keeper, once, as its first stream | both | Messages, 8.2 |
| `input/<id>` | 0 | 1 | guest | keeper | Input of a program, unchanged. Only if the start asked for it |
| `output/<id>` | 0 | 1 | guest | guest | Output of a program, or of its terminal, unchanged |
| `error/<id>` | 0 | 1 | guest | guest | Error output, unchanged. Not with a terminal |
| `files/<id>` | 0 | 2 | keeper | both | One request about files and its answer, section 9 |
| `reports` | 0 | 1 | guest, once | guest | Messages, 8.2 |
| `tunnel` | 1 | 1 | guest, one at a time | both | Packets, 8.4 |

An id is 1 to 64 characters of a to z, 0 to 9 and `-`. The keeper chooses it and never uses one twice. `main` is
the run's own program; every other id is an exec beside it. A stream with another label, lane, class or
opener than a row of this table is a fault, and so is a second `control` or `reports`, or a stream of an id
that was not started. An end that only receives on a stream ends its own direction at once with FIN; bytes in
that direction are a fault.

The bytes of a program are only on `input`, `output` and `error`, and messages only on `control` and `reports`.
So no output of a program is ever read as a message.

### 8.2 The form of a message

| Bytes | Content |
|---|---|
| 4 | Length of what follows, 3 to 1048576 from the keeper and 3 to 16384 from the guest |
| 1 | Kind |
| the rest | One JSON object in UTF-8 |

The reader is strict. It refuses an unknown kind, a kind from the wrong end or on the wrong stream, a member
that the kind does not have, a member that comes twice, a name in other letters, a value out of bounds, and
bytes after the object. A member that is missing has the value 0, false, empty or null. An address is
`ip:port`, or `[ip]:port` for IPv6.

| Kind | Name | From | Members | Meaning |
|---|---|---|---|---|
| `0x01` | configure | keeper | `mac`, `certificate_authority`, `probes`, `resume_seconds`, `canary` (left out when there is none) | Sets up the machine. Once in the life of a guest |
| `0x02` | start | keeper | `id`, `argv`, `dir`, `env`, `input`, `terminal`, `form`, `files` | Starts a program. `env` holds texts NAME=value and is the whole environment. `terminal` is null, or `columns` and `rows`, each 1 to 1000; `input` is true with it. `form` is there only for `main` and never with `root`: JSON text of at most 4096 bytes that says which files an agent needs in its home, and what its hooks look like. The guest writes the files of the home before the program starts, with the rights of the program and no others. `files` is there only with `form`: at most 16 objects with `path` and `text`, 32768 bytes of text in all. Each path is absolute, clean and below `/etc`, and none comes twice. The guest writes them as root before the program starts; the program can read them and not change them. A guest without these steps refuses the members |
| `0x03` | signal | keeper | `id`, `signal` | One of SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGKILL, SIGUSR1, SIGUSR2 to the program and its process group |
| `0x04` | resize | keeper | `id`, `size` | A new size of its terminal: `columns` and `rows` |
| `0x05` | stop | keeper | `grace_seconds`, 0 to 600 | SIGTERM to every process of the program, after the grace SIGKILL to what is left |
| `0x41` | hello | guest | `contract`, `version`, `ended` | The first message on each new link |
| `0x42` | configured | guest | `reached`, `error`, `rule_late` (left out when false) | The machine stands, or why not. `reached` names the probes that accepted a connection |
| `0x43` | started | guest | `id` | The program runs, and its streams are open |
| `0x44` | not started | guest | `id`, `error` | It does not run. No `exited` follows |
| `0x45` | exited | guest | `id`, `status`, `signal` | How it ended. `status` is 0 when `signal` is not 0 |
| `0x46` | stopped | guest | none | After `stop`: no process of the program is left |
| `0x61` | drops | guest, on `reports` | `packets` | How many packets tried to leave past the tunnel, since the start |
| `0x62` | mode | guest, on `reports` | `mode`: `default`, `acceptEdits`, `plan` or `bypassPermissions` | The permission mode of the agent, as its own hook says. It is a claim of the program: the keeper records it and decides nothing by it |

What the guest says has the trust class `guest`. A program that became root can say it too.

### 8.3 The order

1. The keeper opens `control`. The guest answers with `hello`.
2. `ended` false: the keeper sends `configure`, once. With a `canary` the guest first connects to it, once a second,
   and to the probes that are not at the canary's address, until three tries in a row were all closed (a canary is closed
   when refused or ended without its byte; silence is not closed), at most 30 seconds. When the time is over and only
   addresses away from the canary are open, it goes on to the probes. When the canary is open it tries no probe and answers `configured` with an `error` and `rule_late` true.
   Because the reader is strict, a guest without this step refuses a `configure` with a `canary`. The guest tries the probes, builds the network with its filter,
   and answers `configured`. A `start` before `configured` is a fault. With an `error` nothing can
   be started. An address in `reached` is no error: the guest tells it, and the keeper decides. It starts nothing
   unless each one is on the machine's own node.
3. For a `start` the guest opens `output`, `error` and `input` and then sends `started`, or it sends `not started`.
   Messages can overtake the streams, since they have a higher class: the keeper waits for a stream it expects.
4. `exited` can come before the end of the output. At its FIN an output holds everything that the program itself
   wrote, however late the keeper reads. A process that the program left behind can hold the output open: what
   such a process writes is cut, without a sign, after a time of silence, a time of reading or a number of bytes
   that the guest sets, all counted from the end of the program. Input that the program did not take is lost.
5. After `stop` nothing starts: a `start` gets `not started`. `stopped` comes after the last `exited`.
6. When a connection breaks, the guest stops the network of the program at once. When both are back it opens a
   new `tunnel`. The program goes on meanwhile, without a network. A `tunnel` that ends while both stand is
   opened again after a pause.
7. When the link ends, the guest ends the program as after a `stop` and keeps the files. If the keeper ended the
   link with BYE 0, the guest program ends too. Otherwise it makes one new link after another for a limited
   time, and each `hello` there has `ended` true. There a `configure` or a `start` is a fault, and a `stop` is
   answered with `stopped`.
8. A guest whose pod ends stops the program, says `stopped` and sends BYE 0. A BYE 0 from a guest without
   `stopped` before it means that the machine failed, and the run is lost.

### 8.4 The tunnel

Each packet is a length of 2 bytes and one Ethernet frame of that length, 14 to 1514 bytes. There is nothing else on
the stream. Another length is a fault. An end that cannot take a packet drops it, as a network does.

## 9. Files

A `files/<id>` stream carries one request of the keeper and its answer. The form of a message is that of 8.2, with
at most 262144 bytes from either end, and the reader is as strict. What breaks this section is a
fault that ends the link, as in section 8. The keeper gives a request up with RESET. `files.go` is the same in Go.

### 9.1 The messages

| Kind | Name | From | Members |
|---|---|---|---|
| `0x21` | put | keeper | `path` |
| `0x22` | get | keeper | `path`, `without_git`, `max_bytes` |
| `0x23` | clone | keeper | `path`, `url`, `ref`, `commit`, `depth`, `exclude` |
| `0x24` | base | keeper | `path` |
| `0x25` | result | keeper | `form`: `changes` or `patch`, and `max_bytes` |
| `0x26` | live | keeper | `path`, and `phase`: `first`, `run` or `last` |
| `0x71` | done | guest | none |
| `0x72` | cloned | guest | `commit`, `excluded`, `no_list` |
| `0x73` | failed | guest | `code`: `refused`, `not_found`, `too_large`, `changed` or `failed`, and `error` |
| `0x81` | entries | both | `entries`, `notes`: a part of the list, 9.2 |
| `0x82` | data | both | No JSON: the rest of the message is 1 or more bytes of the files |
| `0x83` | end | both | `digest`: SHA-384 over the bytes of all files, 96 hex digits |

"Files" below is: any number of `entries`, then any number of `data`, then `end`. The bytes of the files stand one after another
in the order of the list, and their sizes in the list say where each ends. Where a `data` ends says nothing.

| Request | What follows | Answer | When |
|---|---|---|---|
| put | files from the keeper | done | At any time while the machine stands |
| get | | files. For a single file the list has one entry, with its name | Also after a `stop` and on a later link |
| clone | | `entries` with notes only, then cloned | Before the first `start` |
| base | | done | Once, before the first `start` |
| result | | files | After base, also after a `stop` and on a later link |

`failed` can come in place of any part of an answer. What came before it does not count then.

### 9.2 The list

An entry has `path`, `kind`, `executable`, `size` and `target`.

| Kind | Members beside `path` | Meaning |
|---|---|---|
| `file` | `size`, `executable` | A regular file. No other mode, owner or time is carried |
| `folder` | | A folder. A folder that has entries needs none of its own |
| `link` | `target` | A symbolic link |
| `deleted` | | In a result: the base had it and it is gone |

What a reader refuses, as a fault:

- a path that is empty, starts or ends with `/`, or has a part that is empty, `.` or `..`; a NUL; text that is not
  UTF-8; more than 4096 bytes, 255 in a part, or 128 parts;
- a target that is empty or starts with `/`, has a NUL or more than 4096 bytes, has a `..` after a name, or has
  more `..` than the link has folders above it in the tree. So no link leads out, also not through another;
- a path that comes twice, one below a file, a link or a deleted path, and a file or a link where a folder is needed;
- a list after the first `data`, fewer or more bytes than the list says, another digest, and a missing `end`.

A list has at most 262144 entries and notes, 33554432 bytes of names, and 8589934592 bytes of files, or less if
the request says so. An end that receives more gives the transfer up with `failed` or RESET; that is not a fault.

A note has a `path` and a `reason`. It names what the guest left out and could not send: a device, a pipe, a socket, a
link that leads out, a name that no entry can have. For a clone it names a file that matches an exclude pattern; that file
is there. The path of a note is quoted where it is not plain text, and is for a person only.

### 9.3 What the guest does

- Everything in the program's tree is read and written with the rights of the program, never as root. No link
  on the way to a path is followed.
- put: nothing is put in place before `end` came and the digest is right. A file replaces a file or a link that has its
  path. Nothing is deleted. Files that break 9.2 are answered with `failed` and `refused`, or end the link.
  What a put that was killed left behind goes with the next put, and is named in a note until then.
- clone: only `https`, only to the host of `url`, no redirect. Commands, filters, submodules and helpers that a
  repository can name are off. With `commit`, another commit is refused. Above 10000 names or 1 MiB of them no
  list comes and `no_list` is true. A clone that fails or is given up leaves the folder as it was.
- base: the guest keeps a copy that the program cannot reach. What the program does to `.git` changes nothing in it.
- result: compares that copy with the tree by content. Everything named `.git` is left out on both sides, and links into it.
  Left out and named in a note: a path that git refuses (`GitRefuses` in `names.go`), and in `changes` a path that
  differs from another in case only. A keeper that gets one of these ends the link. `patch` is
  one file, `result.patch`, in the form that `git apply` takes, with binary files, modes and links. It names files with SHA-256
  when the base is in a clone with such names; for files that came by a put it always uses SHA-1. An empty folder is only in
  `changes`.
