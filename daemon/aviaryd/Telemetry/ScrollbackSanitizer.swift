// Takes terminal queries out of the output a run keeps for a terminal that joins late (M3).
//
// A program queries its terminal when it starts (device attributes, cursor position, window and
// title reports, DECRQSS, colour queries) and the terminal answers by typing the reply. The fan-out
// replays the scrollback to a late terminal, which would answer every old query again, and the
// answers would reach the agent as typed input. The guest is untrusted, so it may also send a
// query on purpose. An OSC 52 sequence would set the clipboard of the terminal that replays it.
//
// The sanitizer reads the guest's byte stream, one chunk after another, and returns the same
// bytes without those sequences. It keeps its state between chunks, so a sequence split at a chunk
// edge is found. Live output does not pass through it. What it holds back is bounded: an escape
// sequence, a CSI or an OSC that is longer than its bound is dropped whole, never passed.
// Anything it cannot tell is a query is left as it came.

private let escByte: UInt8 = 0x1B

struct ScrollbackSanitizer: Sendable {
    /// The most bytes held for one CSI sequence. Past it the rest of the sequence is dropped.
    static let csiLimit = 64
    /// The most bytes held for one OSC string. Past it the rest of the string is dropped.
    static let oscLimit = 4096
    /// The most bytes of a DCS header (parameters, intermediates, final) read before the string
    /// is passed or dropped.
    static let dcsHeaderLimit = 16

    private enum Mode: Sendable {
        case ground
        /// After ESC: `held` is ESC and any intermediates.
        case escape
        /// After a CSI introducer: `held` is the whole sequence so far.
        case csi
        /// A CSI past its bound: bytes are dropped up to its final byte.
        case csiIgnore
        /// An OSC string: `held` is the whole string so far.
        case osc
        /// The header of a DCS string: `held` is the whole header so far.
        case dcsHeader
        /// The body of a DCS string that is passed on.
        case dcsPass
        /// A string that is dropped to its terminator (queries, APC, PM, SOS, overlong OSC).
        case swallow
        /// After byte 0xC2, which may start a UTF-8 encoded C1 control.
        case c2
    }

    private var mode = Mode.ground
    private var held: [UInt8] = []
    /// ESC was the last byte of a string: a following `\` ends it, anything else ends it too
    /// and starts a new sequence.
    private var escapeInString = false
    /// A string that is dropped ends at BEL too (an OSC that was too long).
    private var bellEnds = false

    init() {}

    /// The bytes of `input` without the sequences named above.
    mutating func process(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(input.count)
        var index = 0
        while index < input.count {
            if mode == .ground {
                // The common case: copy up to the next byte that may start something.
                var end = index
                while end < input.count, !Self.startsSomething(input[end]) { end += 1 }
                if end > index {
                    out.append(contentsOf: input[index..<end])
                    index = end
                    continue
                }
            }
            step(input[index], into: &out)
            index += 1
        }
        return out
    }

    private static func startsSomething(_ byte: UInt8) -> Bool {
        byte == 0x1B || byte == 0x05 || byte == 0xC2
    }

    // MARK: One byte

    private mutating func step(_ byte: UInt8, into out: inout [UInt8]) {
        switch mode {
        case .ground: ground(byte, into: &out)
        case .c2: c2(byte, into: &out)
        case .escape: escape(byte, into: &out)
        case .csi: csi(byte, into: &out)
        case .csiIgnore:
            if byte == escByte {
                begin(.escape, [byte])
            } else if byte == 0x18 || byte == 0x1A || (0x40...0x7E).contains(byte) {
                reset()
            }
        case .osc, .dcsHeader, .dcsPass, .swallow: string(byte, into: &out)
        }
    }

    /// A control inside a sequence. ENQ is dropped, as in the ground state.
    private func control(_ byte: UInt8, into out: inout [UInt8]) {
        if byte != 0x05 { out.append(byte) }
    }

    private mutating func begin(_ next: Mode, _ bytes: [UInt8]) {
        mode = next
        held = bytes
        escapeInString = false
        bellEnds = false
    }

    private mutating func reset() {
        mode = .ground
        held = []
        escapeInString = false
        bellEnds = false
    }

    private mutating func ground(_ byte: UInt8, into out: inout [UInt8]) {
        switch byte {
        case escByte: begin(.escape, [byte])
        // ENQ makes a terminal send its answerback string.
        case 0x05: break
        case 0xC2: begin(.c2, [byte])
        default: out.append(byte)
        }
    }

    /// A C1 control written in UTF-8 is 0xC2 and a byte from 0x80 to 0x9F. The introducers are
    /// treated as their ESC forms; any other pair is passed.
    private mutating func c2(_ byte: UInt8, into out: inout [UInt8]) {
        let introducer: [UInt8]?
        switch byte {
        case 0x9B: introducer = [escByte, 0x5B]
        case 0x9D: introducer = [escByte, 0x5D]
        case 0x90: introducer = [escByte, 0x50]
        case 0x98, 0x9E, 0x9F: introducer = [escByte, 0x58]
        default: introducer = nil
        }
        guard let introducer else {
            out.append(0xC2)
            reset()
            ground(byte, into: &out)
            return
        }
        // The original two bytes are what a kept sequence is written with.
        reset()
        enter(introducer, original: [0xC2, byte])
    }

    private mutating func escape(_ byte: UInt8, into out: inout [UInt8]) {
        switch byte {
        case escByte:
            begin(.escape, [byte])
        case 0x18, 0x1A:
            reset()
        case 0x00...0x1F:
            // As in a CSI: carried out at once, and the escape sequence goes on.
            control(byte, into: &out)
        case 0x5B, 0x5D, 0x50, 0x58, 0x5E, 0x5F:
            if held == [escByte] {
                reset()
                enter([escByte, byte], original: [escByte, byte])
            } else {
                // An intermediate came first: `ESC SP [` is not an introducer.
                out.append(contentsOf: held)
                out.append(byte)
                reset()
            }
        case 0x5A:
            // DECID: the terminal answers with its device attributes.
            if held == [escByte] {
                reset()
            } else {
                out.append(contentsOf: held)
                out.append(byte)
                reset()
            }
        case 0x20...0x2F:
            if held.count < 4 {
                held.append(byte)
            } else {
                reset()
            }
        default:
            out.append(contentsOf: held)
            out.append(byte)
            reset()
        }
    }

    /// Starts the sequence an introducer names. `original` is what a kept sequence is written
    /// with.
    private mutating func enter(_ introducer: [UInt8], original: [UInt8]) {
        switch introducer[1] {
        case 0x5B: begin(.csi, original)
        case 0x5D: begin(.osc, original)
        case 0x50: begin(.dcsHeader, original)
        default: begin(.swallow, [])
        }
    }

    // MARK: CSI

    private mutating func csi(_ byte: UInt8, into out: inout [UInt8]) {
        switch byte {
        case escByte:
            begin(.escape, [byte])
        case 0x18, 0x1A:
            reset()
        case 0x40...0x7E:
            held.append(byte)
            if !Self.isQuery(csi: held) { out.append(contentsOf: held) }
            reset()
        case 0x20...0x3F:
            held.append(byte)
            if held.count > Self.csiLimit {
                mode = .csiIgnore
                held = []
            }
        case 0x00...0x1F:
            // A control inside a CSI is carried out by the terminal and the sequence goes on, so
            // it is passed at once and never decides anything.
            control(byte, into: &out)
        default:
            // A byte no CSI holds: the terminal drops the sequence.
            reset()
            step(byte, into: &out)
        }
    }

    /// Whether a complete CSI sequence is a query or a report request. `sequence` starts with the
    /// introducer (ESC `[`, or the two bytes of the UTF-8 C1) and ends with the final byte.
    static func isQuery(csi sequence: [UInt8]) -> Bool {
        // Controls inside the sequence are not part of its meaning.
        let body = sequence.dropFirst(2).filter { $0 >= 0x20 }
        guard let final = body.last else { return false }
        let inner = Array(body.dropLast())
        let prefix = inner.first.flatMap { (0x3C...0x3F).contains($0) ? $0 : nil }
        let rest = prefix == nil ? inner : Array(inner.dropFirst())
        let intermediates = rest.filter { (0x20...0x2F).contains($0) }
        let parameters = rest.filter { !(0x20...0x2F).contains($0) }
        let first = Int(String(decoding: parameters.prefix { $0 != 0x3B }, as: UTF8.self))
        let dollar = UInt8(ascii: "$")
        switch final {
        // Device attributes: `c`, `> c`, `= c`.
        case UInt8(ascii: "c"):
            return true
        // Device status and cursor position reports, with or without `?`. `> n` sets a key
        // modifier option and is not a query.
        case UInt8(ascii: "n"):
            return prefix == nil || prefix == UInt8(ascii: "?")
        // Window reports and title reports (and every other window operation).
        case UInt8(ascii: "t"):
            return intermediates.isEmpty && prefix == nil
        // Terminal parameter report.
        case UInt8(ascii: "x"):
            return intermediates.isEmpty && prefix == nil
                && (first == nil || first == 0 || first == 1)
        // Kitty keyboard protocol query.
        case UInt8(ascii: "u"):
            return prefix == UInt8(ascii: "?") && intermediates.isEmpty
        // XTVERSION.
        case UInt8(ascii: "q"):
            return prefix == UInt8(ascii: ">")
        // DECRQM, `$ p` with or without `?`.
        case UInt8(ascii: "p"):
            return intermediates.contains(dollar)
        // Graphics attribute query.
        case UInt8(ascii: "S"):
            return prefix == UInt8(ascii: "?")
        // DECRQCRA and DECRQPSR.
        case UInt8(ascii: "y"):
            return intermediates.contains(UInt8(ascii: "*"))
        case UInt8(ascii: "w"):
            return intermediates.contains(dollar)
        default:
            return false
        }
    }

    // MARK: Strings

    private mutating func string(_ byte: UInt8, into out: inout [UInt8]) {
        if escapeInString {
            escapeInString = false
            if byte == 0x5C {
                finishString(terminator: [escByte, byte], into: &out)
            } else {
                // The terminal ends the string here and reads a new sequence.
                reset()
                begin(.escape, [escByte])
                step(byte, into: &out)
            }
            return
        }
        switch byte {
        case escByte:
            escapeInString = true
        case 0x07 where mode == .osc || (mode == .swallow && bellEnds):
            finishString(terminator: [byte], into: &out)
        case 0x18, 0x1A:
            if mode == .dcsPass { out.append(byte) }
            reset()
        default:
            collect(byte, into: &out)
        }
    }

    private mutating func collect(_ byte: UInt8, into out: inout [UInt8]) {
        switch mode {
        case .osc:
            held.append(byte)
            if held.count > Self.oscLimit {
                // Longer than any query: dropped to its end, never passed (a query may sit at its
                // tail).
                mode = .swallow
                bellEnds = true
                held = []
            }
        case .dcsHeader:
            held.append(byte)
            let header = held.dropFirst(2)
            if (0x40...0x7E).contains(byte) {
                let marks = header.filter { (0x20...0x2F).contains($0) }
                let query =
                    byte == UInt8(ascii: "q")
                    && (marks.contains(UInt8(ascii: "$")) || marks.contains(UInt8(ascii: "+")))
                if query {
                    mode = .swallow
                } else {
                    out.append(contentsOf: held)
                    mode = .dcsPass
                }
                held = []
            } else if header.count > Self.dcsHeaderLimit || byte < 0x20 || byte > 0x7E {
                mode = .swallow
                held = []
            }
        case .dcsPass:
            out.append(byte)
        default:
            break
        }
    }

    private mutating func finishString(terminator: [UInt8], into out: inout [UInt8]) {
        switch mode {
        case .osc:
            if !Self.isQuery(osc: held.dropFirst(2)) {
                out.append(contentsOf: held)
                out.append(contentsOf: terminator)
            }
        case .dcsHeader:
            // Ended before its final byte: dropped.
            break
        case .dcsPass:
            out.append(contentsOf: terminator)
        default:
            break
        }
        reset()
    }

    /// Whether an OSC payload (`Ps ; Pt`) asks the terminal for something or sets the clipboard.
    static func isQuery(osc payload: ArraySlice<UInt8>) -> Bool {
        let fields = payload.split(separator: 0x3B, omittingEmptySubsequences: false)
        if let command = fields.first, command.elementsEqual("52".utf8) { return true }
        return fields.dropFirst().contains { $0.elementsEqual("?".utf8) }
    }
}
