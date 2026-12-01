/// The terminal filter of spec 7.7 (review T2, test S-7, amendment B10).
///
/// The shim runs this over everything the agent prints before it reaches the user's terminal.
/// The agent is an adversarial program, so the filter is an allow-list at the byte level: it
/// never forwards a byte it has not classified, and it rebuilds every sequence it keeps.
///
/// What passes:
/// - printable ASCII, C0 controls and DEL, and valid UTF-8 text;
/// - CSI sequences (cursor, colour, modes), except the title-report requests `CSI 20 t` and
///   `CSI 21 t` (CVE-2024-38396);
/// - ESC sequences that are not strings (`ESC c`, `ESC ( B`, `ESC 7`);
/// - OSC 0, 1 and 2 (titles) cleaned to at most 256 printable characters;
/// - OSC 8 hyperlinks whose target is `http` or `https`, with empty parameters or one `id=`.
///
/// What is dropped: every other OSC (52, 1337, 7, 133, 633 and so on), all DCS, APC, PM and SOS
/// strings, and every other byte that could act as a C1 control.
///
/// Choices the specification does not state:
/// - Spec is silent: raw 8-bit C1 bytes (0x80 to 0x9F). A byte in that range is a C1 introducer
///   only when it is not a valid UTF-8 continuation byte, so UTF-8 text such as `E2 80 9C` is
///   not broken. Ground text keeps only valid UTF-8: stray 8-bit bytes are dropped, and so are
///   the scalars U+0080 to U+009F (`C2 80` to `C2 9F`), which some terminals read as C1.
///   The output never holds a raw C1 byte outside a valid multi-byte character; introducers
///   that pass (CSI) are written in the 7-bit form `ESC [`.
/// - Spec is silent: a C0 control (other than ESC, CAN, SUB) inside a CSI aborts the CSI, which
///   is dropped, and the control then passes as ordinary text. Terminals that run the control
///   and finish the CSI would see less than they otherwise would, never more.
/// - Spec is silent: OSC 8 parameters other than empty or `id=` with up to 64 of `A-Za-z0-9._-`
///   drop the link. A target must be printable ASCII (no spaces or controls).
/// - Spec is silent: a title is cut at 256 Unicode scalars, not grapheme clusters. Control,
///   bidirectional override and line separator scalars are removed. A title whose raw form is
///   longer than the hold-back limit is dropped, not cut.
/// - CSI `t` with a first parameter of 20 or 21 is dropped with any private prefix, any
///   intermediates, any leading zeros and any further parameters.
///
/// The output for a stream is the same for every way of cutting the stream into chunks. The
/// filter holds back at most `maxHeld` bytes of an unfinished sequence; a longer one is dropped
/// up to its terminator.
public struct TerminalFilter: Sendable {
    /// The most bytes of an unfinished sequence the filter keeps (spec 7.7).
    public static let maxHeld = 4096
    /// The longest title that passes, in Unicode scalars.
    public static let maxTitleScalars = 256

    private enum Mode: Sendable {
        case ground
        case esc
        case escIntermediate
        case csi
        case csiDiscard
        case string
        case stringEsc
    }

    private static let esc: UInt8 = 0x1B
    private static let bel: UInt8 = 0x07
    private static let can: UInt8 = 0x18
    private static let sub: UInt8 = 0x1A

    private var mode = Mode.ground
    /// In ground: the unfinished UTF-8 character. In `csi`: the bytes after the introducer. In
    /// `string`: the bytes of an OSC after the introducer.
    private var buffer: [UInt8] = []
    private var need = 0
    private var low: UInt8 = 0x80
    private var high: UInt8 = 0xBF
    private var stringIsOSC = false
    private var discarding = false
    private var out: [UInt8] = []

    public init() {
        buffer.reserveCapacity(64)
    }

    /// The number of bytes of an unfinished sequence or character held back now.
    public var heldByteCount: Int {
        switch mode {
        case .ground: return buffer.count
        case .esc, .stringEsc: return buffer.count + (mode == .esc ? 1 : 3)
        case .csiDiscard: return 0
        case .escIntermediate: return buffer.count + 1
        case .csi, .string: return buffer.count + 2
        }
    }

    /// Filters one chunk. Bytes of an unfinished sequence stay in the filter for the next call.
    public mutating func filter(_ bytes: some Sequence<UInt8>) -> [UInt8] {
        out.removeAll(keepingCapacity: true)
        for byte in bytes { step(byte) }
        return out
    }

    /// Ends the stream: an unfinished sequence or character is dropped and the filter is reset.
    public mutating func finish() -> [UInt8] {
        self = TerminalFilter()
        return []
    }

    // MARK: Classification

    private mutating func step(_ b: UInt8) {
        var isContinuation = false
        var isLead = false
        if need > 0 {
            if b >= low && b <= high {
                need -= 1
                low = 0x80
                high = 0xBF
                isContinuation = true
            } else {
                need = 0
            }
        }
        if !isContinuation {
            switch b {
            case 0xC2...0xDF: begin(1, 0x80, 0xBF)
            case 0xE0: begin(2, 0xA0, 0xBF)
            case 0xE1...0xEC, 0xEE, 0xEF: begin(2, 0x80, 0xBF)
            case 0xED: begin(2, 0x80, 0x9F)
            case 0xF0: begin(3, 0x90, 0xBF)
            case 0xF1...0xF3: begin(3, 0x80, 0xBF)
            case 0xF4: begin(3, 0x80, 0x8F)
            default: break
            }
            isLead = need > 0
        }
        handle(b, continuation: isContinuation, lead: isLead)
    }

    private mutating func begin(_ count: Int, _ lo: UInt8, _ hi: UInt8) {
        need = count
        low = lo
        high = hi
    }

    // MARK: State machine

    private mutating func handle(_ b: UInt8, continuation: Bool, lead: Bool) {
        switch mode {
        case .ground: ground(b, continuation, lead)
        case .esc: afterEscape(b, continuation, lead)
        case .escIntermediate: escapeIntermediate(b, continuation, lead)
        case .csi: csi(b, continuation, lead)
        case .csiDiscard: csiDiscard(b, continuation, lead)
        case .string: string(b, continuation, lead)
        case .stringEsc: stringEscape(b, continuation, lead)
        }
    }

    private mutating func ground(_ b: UInt8, _ continuation: Bool, _ lead: Bool) {
        if !continuation { buffer.removeAll(keepingCapacity: true) }  // an unfinished character
        if continuation {
            buffer.append(b)
            if need == 0 {
                // C2 80 to C2 9F is a C1 control as a scalar: drop it.
                if !(buffer.count == 2 && buffer[0] == 0xC2 && buffer[1] < 0xA0) {
                    out.append(contentsOf: buffer)
                }
                buffer.removeAll(keepingCapacity: true)
            }
            return
        }
        if lead {
            buffer.append(b)
            return
        }
        switch b {
        case Self.esc: mode = .esc
        case 0x9B: startCSI()
        case 0x9D: startString(osc: true)
        case 0x90, 0x98, 0x9E, 0x9F: startString(osc: false)
        case 0x00...0x7F: out.append(b)
        default: break  // other C1 bytes, stray 8-bit bytes and invalid UTF-8
        }
    }

    private mutating func startCSI() {
        buffer.removeAll(keepingCapacity: true)
        mode = .csi
    }

    private mutating func startString(osc: Bool) {
        buffer.removeAll(keepingCapacity: true)
        stringIsOSC = osc
        discarding = !osc
        mode = .string
    }

    private mutating func afterEscape(_ b: UInt8, _ continuation: Bool, _ lead: Bool) {
        switch b {
        case 0x5B: startCSI()  // [
        case 0x5D: startString(osc: true)  // ]
        case 0x50, 0x5F, 0x5E, 0x58: startString(osc: false)  // P _ ^ X
        case 0x5C: mode = .ground  // a lone ST ends nothing
        case 0x20...0x2F:
            buffer.removeAll(keepingCapacity: true)
            buffer.append(b)
            mode = .escIntermediate
        case 0x30...0x7E:
            out.append(Self.esc)
            out.append(b)
            mode = .ground
        case Self.can, Self.sub: mode = .ground
        case Self.esc: break
        default:
            // The ESC is dropped, never written alone: a later byte could join it.
            mode = .ground
            ground(b, continuation, lead)
        }
    }

    private mutating func escapeIntermediate(_ b: UInt8, _ continuation: Bool, _ lead: Bool) {
        switch b {
        case 0x20...0x2F:
            if buffer.count < Self.maxHeld - 2 {
                buffer.append(b)
            } else {
                buffer.removeAll(keepingCapacity: true)
                mode = .csiDiscard
            }
        case 0x30...0x7E:
            // `ESC %` leaves or enters UTF-8 and `ESC SP F`, `ESC SP G` switch 8-bit controls:
            // either could make a terminal read bytes this filter passed as text as C1 controls
            // (an 8-bit OSC 52). They are dropped.
            let changesCoding =
                buffer.first == 0x25 || (buffer == [0x20] && (b == 0x46 || b == 0x47))
            if !changesCoding {
                out.append(Self.esc)
                out.append(contentsOf: buffer)
                out.append(b)
            }
            buffer.removeAll(keepingCapacity: true)
            mode = .ground
        case Self.can, Self.sub:
            buffer.removeAll(keepingCapacity: true)
            mode = .ground
        case Self.esc:
            buffer.removeAll(keepingCapacity: true)
            mode = .esc
        default:
            buffer.removeAll(keepingCapacity: true)
            mode = .ground
            ground(b, continuation, lead)
        }
    }

    private mutating func csi(_ b: UInt8, _ continuation: Bool, _ lead: Bool) {
        switch b {
        case 0x20...0x3F:
            if buffer.count < Self.maxHeld - 2 {
                buffer.append(b)
            } else {
                buffer.removeAll(keepingCapacity: true)
                mode = .csiDiscard
            }
        case 0x40...0x7E:
            if !Self.isTitleReport(buffer, final: b) {
                out.append(Self.esc)
                out.append(0x5B)
                out.append(contentsOf: buffer)
                out.append(b)
            }
            buffer.removeAll(keepingCapacity: true)
            mode = .ground
        case Self.can, Self.sub:
            buffer.removeAll(keepingCapacity: true)
            mode = .ground
        case Self.esc:
            buffer.removeAll(keepingCapacity: true)
            mode = .esc
        default:
            buffer.removeAll(keepingCapacity: true)
            mode = .ground
            ground(b, continuation, lead)
        }
    }

    private mutating func csiDiscard(_ b: UInt8, _ continuation: Bool, _ lead: Bool) {
        switch b {
        case 0x20...0x3F: break
        case 0x40...0x7E, Self.can, Self.sub: mode = .ground
        case Self.esc: mode = .esc
        default:
            mode = .ground
            ground(b, continuation, lead)
        }
    }

    /// `CSI 20 t` and `CSI 21 t` (spec 7.7): the first parameter of a `t` sequence, read as a
    /// number, is 20 or 21.
    private static func isTitleReport(_ params: [UInt8], final: UInt8) -> Bool {
        guard final == 0x74 else { return false }
        var value = 0
        var sawDigit = false
        for byte in params {
            // A prefix or an intermediate byte before the first digit is skipped.
            if !sawDigit && (byte <= 0x2F || (byte >= 0x3C && byte <= 0x3F)) { continue }
            if byte >= 0x30 && byte <= 0x39 {
                sawDigit = true
                value = min(value * 10 + Int(byte - 0x30), 100_000)
            } else {
                break
            }
        }
        return sawDigit && (value == 20 || value == 21)
    }

    // MARK: Strings

    private mutating func string(_ b: UInt8, _ continuation: Bool, _ lead: Bool) {
        if continuation || lead {
            collect(b)
            return
        }
        switch b {
        case Self.bel:
            if stringIsOSC { finishString(viaBEL: true) }
        case 0x9C: finishString(viaBEL: false)
        case Self.can, Self.sub: endString()
        case Self.esc: mode = .stringEsc
        case 0x80...0x9F:
            // A C1 introducer or other C1 byte inside a string: the string is abandoned.
            endString()
            ground(b, false, false)
        default: collect(b)
        }
    }

    private mutating func stringEscape(_ b: UInt8, _ continuation: Bool, _ lead: Bool) {
        if b == 0x5C {
            finishString(viaBEL: false)
        } else {
            endString()
            mode = .esc
            afterEscape(b, continuation, lead)
        }
    }

    private mutating func collect(_ b: UInt8) {
        if discarding { return }
        if buffer.count >= Self.maxHeld - 2 {
            buffer.removeAll(keepingCapacity: true)
            discarding = true
        } else {
            buffer.append(b)
        }
    }

    private mutating func endString() {
        buffer.removeAll(keepingCapacity: true)
        discarding = false
        mode = .ground
    }

    private mutating func finishString(viaBEL: Bool) {
        if stringIsOSC && !discarding {
            emitOSC(terminator: viaBEL ? [Self.bel] : [Self.esc, 0x5C])
        }
        endString()
    }

    private mutating func emitOSC(terminator: [UInt8]) {
        guard let semi = buffer.firstIndex(of: 0x3B) else { return }
        let command = buffer[buffer.startIndex..<semi]
        let rest = buffer[(semi + 1)...]
        if command.elementsEqual([0x30]) || command.elementsEqual([0x31])
            || command.elementsEqual([0x32])
        {
            let title = Self.cleanTitle(rest)
            out.append(contentsOf: [Self.esc, 0x5D])
            out.append(contentsOf: command)
            out.append(0x3B)
            out.append(contentsOf: title)
            out.append(contentsOf: terminator)
        } else if command.elementsEqual([0x38]) {
            guard let second = rest.firstIndex(of: 0x3B) else { return }
            let params = rest[rest.startIndex..<second]
            let target = rest[(second + 1)...]
            guard Self.linkParametersAllowed(params), Self.linkTargetAllowed(target) else {
                return
            }
            out.append(contentsOf: [Self.esc, 0x5D, 0x38, 0x3B])
            out.append(contentsOf: params)
            out.append(0x3B)
            out.append(contentsOf: target)
            out.append(contentsOf: terminator)
        }
    }

    /// Empty, or one `id=` with up to 64 of `A-Za-z0-9._-`.
    private static func linkParametersAllowed(_ params: ArraySlice<UInt8>) -> Bool {
        if params.isEmpty { return true }
        let prefix: [UInt8] = [0x69, 0x64, 0x3D]
        guard params.starts(with: prefix) else { return false }
        let value = params.dropFirst(3)
        guard !value.isEmpty, value.count <= 64 else { return false }
        return value.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D
        }
    }

    /// Empty (closes a link), or `http://` or `https://` (any case) with a host and printable
    /// ASCII only.
    private static func linkTargetAllowed(_ target: ArraySlice<UInt8>) -> Bool {
        if target.isEmpty { return true }
        guard target.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return false }
        var lower: [UInt8] = []
        for byte in target.prefix(8) {
            lower.append(byte | (byte >= 0x41 && byte <= 0x5A ? 0x20 : 0))
        }
        let http = Array("http://".utf8)
        let https = Array("https://".utf8)
        if lower.starts(with: https) { return target.count > https.count }
        if lower.starts(with: http) { return target.count > http.count }
        return false
    }

    private static func cleanTitle(_ raw: ArraySlice<UInt8>) -> [UInt8] {
        let text = String(decoding: raw, as: UTF8.self)
        var result: [UInt8] = []
        var count = 0
        for scalar in text.unicodeScalars {
            if count == maxTitleScalars { break }
            let v = scalar.value
            if v < 0x20 || (v >= 0x7F && v <= 0x9F) { continue }
            if v == 0x061C || v == 0x200E || v == 0x200F || (v >= 0x2028 && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069) || v == 0xFEFF || (v >= 0xFFF9 && v <= 0xFFFB)
            {
                continue
            }
            result.append(contentsOf: Array(String(scalar).utf8))
            count += 1
        }
        return result
    }
}
