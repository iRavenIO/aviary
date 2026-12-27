import AppKit
import AviaryKit
import Darwin
import Foundation
import Observation
import os

// The Terminal tab's side of the terminal channel (changed).
//
// The guest's output is untrusted. `TerminalOutputGuard` removes every control string that could
// reach beyond the terminal's own screen before SwiftTerm sees a byte: links (OSC 8), titles
// (OSC 0, 1, 2), the directory and notification strings, and every other OSC, DCS, APC, PM and
// SOS string. It also removes the window report requests (CSI ... t), so the terminal never
// answers a title or size report for the guest. The view repeats the same refusals in its
// delegate, as a second layer.
//
// One exception: an OSC 52 *set* is still removed from the stream, but its text is
// checked by `TerminalClipboard` and handed on. `TerminalClipboardGate` writes it to the Mac's
// clipboard only shortly after a click in that terminal view that went to the program, once per
// click. The OSC 52 query is removed and never answered.

/// Removes the control strings of an untrusted byte stream. It keeps its state between calls, so
/// a sequence split across two chunks is still found.
public struct TerminalOutputGuard: Sendable {
    /// The longest control string that is swallowed. A longer one ends here: the rest shows as text.
    static let maxStringLength = 8192
    /// The longest CSI sequence held back. A longer one is dropped whole.
    static let maxCSILength = 64
    /// The most digits read for an OSC's number.
    static let maxOSCNumberLength = 4

    private enum State: Sendable {
        case ground
        case escape
        /// After `ESC` and one or more intermediates (0x20 to 0x2F), held in `held`.
        case escapeIntermediate
        case csi
        /// A CSI that grew past `maxCSILength`: dropped, and swallowed up to its final byte.
        case csiSwallow
        /// After `ESC ]`: the OSC's number is read, to find OSC 52.
        case oscNumber
        /// Inside OSC, DCS, APC, PM or SOS. `bellEnds` is true for OSC.
        case string(bellEnds: Bool)
        /// After an ESC inside a string.
        case stringEscape(bellEnds: Bool)
        /// Inside an OSC 52, after `52;`: its body is kept for `TerminalClipboard`.
        case clipboard
        /// After an ESC inside an OSC 52.
        case clipboardEscape
    }

    private var state = State.ground
    private var held: [UInt8] = []
    private var swallowed = 0
    private var oscNumber: [UInt8] = []
    /// The body of the OSC 52 being read. Never longer than `TerminalClipboard.maxBodyBytes`.
    private var clipboardBody: [UInt8] = []
    /// True when the OSC 52 being read grew past the limit: it is refused, its bytes are dropped.
    private var clipboardOverflow = false
    private var pendingClipboard: String?

    /// The count of control strings and requests removed so far.
    public private(set) var removed = 0
    /// The count of OSC 52 strings refused: queries, bodies that are too long, not base64, not
    /// UTF-8, empty, or cut off by CAN, SUB or another sequence.
    public private(set) var clipboardRefused = 0

    public init() {}

    /// The bytes of an OSC 52 body held now. For tests: it stays bounded.
    var heldClipboardBytes: Int { clipboardBody.count }

    /// The bytes that may go on to the terminal.
    public mutating func filter(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(input.count)
        for byte in input { step(byte, into: &out) }
        return out
    }

    /// The text of the last OSC 52 set that passed the checks since the last call, once. Only the
    /// newest one is kept.
    public mutating func takeClipboardText() -> String? {
        defer { pendingClipboard = nil }
        return pendingClipboard
    }

    private mutating func step(_ byte: UInt8, into out: inout [UInt8]) {
        switch state {
        case .ground:
            if byte == 0x1B {
                state = .escape
            } else {
                out.append(byte)
            }
        case .escape:
            escape(byte, into: &out)
        case .escapeIntermediate:
            escapeIntermediate(byte, into: &out)
        case .csi:
            csi(byte, into: &out)
        case .csiSwallow:
            switch byte {
            case 0x40...0x7E, 0x19, 0x1A, 0xA0...0xFF: state = .ground
            case 0x1B: state = .escape
            case 0x80...0x9F: c1(byte)
            default: break
            }
        case .oscNumber:
            if byte == 0x3B, oscNumber == [0x35, 0x32] {  // "52;"
                oscNumber = []
                clipboardBody = []
                clipboardOverflow = false
                state = .clipboard
            } else if byte >= 0x30, byte <= 0x39, oscNumber.count < Self.maxOSCNumberLength {
                oscNumber.append(byte)
                swallowed += 1
            } else {
                // Any other OSC: swallowed as before, this byte included.
                oscNumber = []
                state = .string(bellEnds: true)
                step(byte, into: &out)
            }
        case .string(let bellEnds):
            if byte == 0x1B {
                state = .stringEscape(bellEnds: bellEnds)
            } else if byte == 0x18 || byte == 0x1A || (bellEnds && byte == 0x07) {
                endString()
            } else {
                swallowed += 1
                if swallowed > Self.maxStringLength { endString() }
            }
        case .stringEscape:
            if byte == 0x5C {
                endString()
            } else {
                // Another sequence begins: the string is over and the byte follows an ESC.
                endString()
                state = .escape
                escape(byte, into: &out)
            }
        case .clipboard:
            clipboard(byte)
        case .clipboardEscape:
            if byte == 0x5C {
                finishClipboard()
            } else {
                // Cut off by another sequence: refused, and the byte follows an ESC.
                refuseClipboard()
                state = .escape
                escape(byte, into: &out)
            }
        }
    }

    /// One byte of an OSC 52 body. BEL or ST ends it; CAN or SUB cancel it. A body past the limit
    /// is dropped at once, so memory stays bounded, and the rest is swallowed up to its end.
    private mutating func clipboard(_ byte: UInt8) {
        switch byte {
        case 0x1B:
            state = .clipboardEscape
        case 0x07:
            finishClipboard()
        case 0x18, 0x1A:
            refuseClipboard()
        default:
            if clipboardOverflow { return }
            if clipboardBody.count < TerminalClipboard.maxBodyBytes {
                clipboardBody.append(byte)
            } else {
                clipboardOverflow = true
                clipboardBody = []
            }
        }
    }

    private mutating func finishClipboard() {
        if clipboardOverflow {
            refuseClipboard()
            return
        }
        switch TerminalClipboard.text(fromBody: clipboardBody) {
        case .success(let text):
            pendingClipboard = text
            clipboardBody = []
            endString()
        case .failure:
            refuseClipboard()
        }
    }

    private mutating func refuseClipboard() {
        clipboardRefused += 1
        clipboardBody = []
        clipboardOverflow = false
        endString()
    }

    private mutating func endString() {
        state = .ground
        swallowed = 0
        oscNumber = []
        removed += 1
    }

    // The guard never lets SwiftTerm 1.11.2's parser leave its ground state on a byte the guard
    // passed, except inside a whole escape or CSI sequence that the guard passes at once and
    // that ends in ground. So SwiftTerm is in ground whenever the guard is, and every byte the
    // guard passes in ground is shown as text or run as a C0 control there. An ESC is never
    // passed on its own: it is held with its sequence, and dropped with it when the sequence
    // goes wrong. A C1 byte (0x80 to 0x9F) or a byte from 0xA0 on inside a sequence, where
    // SwiftTerm reads it as a control or an error, is never passed. `TerminalParserModel` in the
    // tests holds SwiftTerm's table and checks this on random streams.

    private mutating func escape(_ byte: UInt8, into out: inout [UInt8]) {
        switch byte {
        case 0x5D:  // ]  OSC
            state = .oscNumber
            oscNumber = []
        case 0x50, 0x58, 0x5E, 0x5F:  // P X ^ _  DCS, SOS, PM, APC
            state = .string(bellEnds: false)
        case 0x5B:  // [  CSI
            state = .csi
            held = [0x1B, 0x5B]
        case 0x20...0x2F:  // An intermediate: held until the final byte.
            state = .escapeIntermediate
            held = [0x1B, byte]
        case 0x30...0x7E:  // A two-byte escape: SwiftTerm runs it and is in ground again.
            out.append(0x1B)
            out.append(byte)
            state = .ground
        case 0x1B, 0x7F:
            // ESC ESC: the first is void. DEL: SwiftTerm ignores it and stays in escape.
            break
        case 0x00...0x18, 0x1C...0x1F:
            // SwiftTerm runs a C0 control inside an escape and stays there. The ESC is not
            // passed yet, so the control runs alone, in ground.
            out.append(byte)
        case 0x80...0x9F:
            c1(byte)
        default:
            // 0x19, 0x1A and bytes from 0xA0 on end the escape in SwiftTerm: both go.
            state = .ground
            removed += 1
        }
    }

    private mutating func escapeIntermediate(_ byte: UInt8, into out: inout [UInt8]) {
        switch byte {
        case 0x30...0x7E:
            out.append(contentsOf: held)
            out.append(byte)
            held = []
            state = .ground
        case 0x1B:
            held = []
            state = .escape
        case 0x80...0x9F:
            c1(byte)
        case 0x19, 0x1A, 0xA0...0xFF:
            held = []
            state = .ground
            removed += 1
        default:
            // Intermediates, C0 controls and DEL: SwiftTerm stays in the sequence.
            held.append(byte)
            if held.count > Self.maxCSILength {
                held = []
                state = .ground
                removed += 1
            }
        }
    }

    private mutating func csi(_ byte: UInt8, into out: inout [UInt8]) {
        switch byte {
        case 0x40...0x7E:
            // The final byte. `t` is the window manipulation and report family.
            if byte == 0x74 {
                removed += 1
            } else {
                out.append(contentsOf: held)
                out.append(byte)
            }
            held = []
            state = .ground
        case 0x1B:
            // Cut off by a new sequence: the part held is dropped.
            held = []
            state = .escape
        case 0x80...0x9F:
            c1(byte)
        case 0x19, 0x1A, 0xA0...0xFF:
            held = []
            state = .ground
            removed += 1
        default:
            // Parameters, intermediates, C0 controls (CAN too) and DEL: SwiftTerm stays in
            // the sequence, so they are held with it.
            held.append(byte)
            if held.count > Self.maxCSILength {
                held = []
                state = .csiSwallow
                removed += 1
            }
        }
    }

    /// A C1 byte inside a sequence, where SwiftTerm reads it as a control. It is never passed,
    /// and what was held is dropped. The introducers start the same swallowing as their 7-bit
    /// forms (an 8-bit OSC 52 is swallowed, never handed on); the other C1 bytes are dropped.
    private mutating func c1(_ byte: UInt8) {
        held = []
        switch byte {
        case 0x9D:
            state = .string(bellEnds: true)
        case 0x90, 0x98, 0x9E, 0x9F:
            state = .string(bellEnds: false)
        case 0x9B:
            state = .csi
            held = [0x1B, 0x5B]
        default:
            state = .ground
            removed += 1
        }
    }
}

/// The checks of an OSC 52 set from the guest. The body is `Pc;Pd`: `Pc` names
/// selections and is ignored (the target is always the Mac's general clipboard), `Pd` is the
/// text in base64. Everything here is pure, so tests drive it without a pasteboard.
public enum TerminalClipboard {
    /// The most text the guest may set, in bytes once decoded. A larger text is refused whole.
    public static let maxDecodedBytes = 1 << 20
    /// The longest selection parameter read. Xterm's names are a few letters.
    static let maxSelectionBytes = 32
    /// The longest base64 payload that can decode to `maxDecodedBytes`.
    static let maxPayloadBytes = (maxDecodedBytes + 2) / 3 * 4
    /// The longest OSC 52 body kept: selection, `;` and payload.
    public static let maxBodyBytes = maxSelectionBytes + 1 + maxPayloadBytes

    public enum Refusal: Error, Equatable, Sendable {
        /// The `?` query: the guest may never read the clipboard.
        case query
        /// No `;`, or a selection parameter that is too long.
        case malformed
        case notBase64
        case tooLarge
        case notUTF8
        /// Nothing left to write. Xterm clears the clipboard on an empty set;
        /// here an empty set is refused, so the guest can never clear the Mac's clipboard.
        case empty
    }

    /// The text an OSC 52 body sets, checked and cleaned, or why it is refused.
    public static func text(fromBody body: [UInt8]) -> Result<String, Refusal> {
        guard body.count <= maxBodyBytes, let split = body.firstIndex(of: 0x3B) else {
            return .failure(body.count > maxBodyBytes ? .tooLarge : .malformed)
        }
        guard split <= maxSelectionBytes else { return .failure(.malformed) }
        let payload = body[(split + 1)...]
        if payload.contains(0x3F) { return .failure(.query) }  // "?"
        if payload.isEmpty { return .failure(.empty) }
        guard payload.count <= maxPayloadBytes else { return .failure(.tooLarge) }
        guard let decoded = Data(base64Encoded: Data(payload)) else {
            return .failure(.notBase64)
        }
        guard decoded.count <= maxDecodedBytes else { return .failure(.tooLarge) }
        let bytes = [UInt8](decoded)
        let text = String(decoding: bytes, as: UTF8.self)
        // Decoding replaces a bad sequence, so a text that does not give back the same bytes
        // was not valid UTF-8.
        guard text.utf8.elementsEqual(bytes) else { return .failure(.notUTF8) }
        let cleaned = clean(text)
        guard !cleaned.isEmpty else { return .failure(.empty) }
        return .success(cleaned)
    }

    /// `text` without control characters: C0 other than tab, line feed and carriage return,
    /// DEL, C1, and format characters (category Cf) other than the zero-width joiner and
    /// non-joiner. Escape sequences (CSI, and OSC, DCS, APC, PM and SOS strings, in their 7-bit
    /// and 8-bit forms) are removed whole, so no part of them reaches the clipboard.
    public static func clean(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var scalars = text.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = nil
        func next() -> Unicode.Scalar? {
            if let scalar = pending {
                pending = nil
                return scalar
            }
            return scalars.next()
        }
        while let scalar = next() {
            switch scalar.value {
            case 0x1B:
                guard let kind = next() else { break }
                switch kind.value {
                case 0x5B: pending = skipCSI(next)
                case 0x5D, 0x50, 0x58, 0x5E, 0x5F: pending = skipString(next)
                case 0x20...0x7E: break  // A two-character escape: both go.
                default: pending = kind
                }
            case 0x9B:
                pending = skipCSI(next)
            case 0x9D, 0x90, 0x98, 0x9E, 0x9F:
                pending = skipString(next)
            case 0x09, 0x0A, 0x0D:
                out.append(scalar)
            case 0x00...0x1F, 0x7F...0x9F:
                break
            case 0x200C, 0x200D:
                out.append(scalar)  // Joiners that Persian and other scripts need.
            default:
                // Format characters (bidi overrides, invisible marks) could hide what is pasted.
                if scalar.properties.generalCategory != .format { out.append(scalar) }
            }
        }
        return String(out)
    }

    /// Skips the parameters and the final character of a CSI. Returns a character that ended it
    /// without being part of it, to be read again.
    private static func skipCSI(_ next: () -> Unicode.Scalar?) -> Unicode.Scalar? {
        while let scalar = next() {
            switch scalar.value {
            case 0x20...0x3F: continue
            case 0x40...0x7E: return nil
            default: return scalar
            }
        }
        return nil
    }

    /// Skips a string up to BEL, ST (`ESC \` or 0x9C) or the end of the text.
    private static func skipString(_ next: () -> Unicode.Scalar?) -> Unicode.Scalar? {
        while let scalar = next() {
            switch scalar.value {
            case 0x07, 0x9C: return nil
            case 0x1B:
                guard let after = next() else { return nil }
                if after.value == 0x5C { return nil }
                return after
            default: continue
            }
        }
        return nil
    }
}

/// Where a terminal writes the text the guest set. Tests use a private one, so they never touch
/// the Mac's general pasteboard.
@MainActor public protocol TerminalPasteboard: AnyObject {
    /// Replaces the clipboard's content with `text`, as plain text only.
    func writePlainText(_ text: String)
    /// Grows by one at every change of the clipboard's content.
    var changeCount: Int { get }
}

extension NSPasteboard: TerminalPasteboard {
    public func writePlainText(_ text: String) {
        clearContents()
        setString(text, forType: .string)
    }
}

/// The gate of one terminal view between an OSC 52 text and the Mac's clipboard. It
/// opens on a click in that view that went to the program (`opens`) and writes at most one text
/// per click, within `window` seconds of it, and only while the clipboard is as it was at the
/// click. Keys, the Mac's own selection and its Copy never open it. A refused text is dropped
/// without a word and counted.
@MainActor public final class TerminalClipboardGate {
    /// How long after a click the guest may set the clipboard, in seconds. Three
    /// seconds, not one. Claude Code sends its copy up to about three seconds after the release
    /// so one second refused it.
    public static let window: TimeInterval = 3

    /// Why a text was refused, for the log. The text itself is never logged.
    public enum Refusal: String, Sendable {
        case noClick = "no click"
        case tooLate = "the click is too old"
        case clipboardChanged = "the clipboard changed since the click"
        case badText = "the text is empty or too long"
    }

    /// The reason of the last refusal; nil after a write.
    public private(set) var lastRefusal: Refusal?
    private static let log = Logger(subsystem: "com.iraven.aviary", category: "clipboard")

    public private(set) var written = 0
    public private(set) var refused = 0
    /// Called after a write with the count of characters written.
    public var onWrite: ((Int) -> Void)?
    private let pasteboard: any TerminalPasteboard
    private let clock: () -> TimeInterval
    private var lastGesture: TimeInterval?
    private var changeCountAtGesture = 0

    /// `clock` gives seconds on a clock that never goes back.
    public init(
        pasteboard: any TerminalPasteboard,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.pasteboard = pasteboard
        self.clock = clock
    }

    /// Whether a mouse button released in the view opens the gate: only a left or middle button
    /// whose click went to the program, so mouse reporting is on, with neither Option (the Mac's
    /// own selection) nor Command held. The right button opens the view's menu.
    public static func opens(
        button: Int, programHasMouse: Bool, option: Bool, command: Bool
    ) -> Bool {
        (button == 0 || button == 2) && programHasMouse && !option && !command
    }

    /// A click that `opens` accepts was released in the view.
    public func noteGesture() {
        lastGesture = clock()
        changeCountAtGesture = pasteboard.changeCount
    }

    /// Writes `text` when a click was recent enough and not used yet, and the clipboard did not
    /// change since; returns whether it wrote. The text is checked again here, so a caller that
    /// skipped `TerminalClipboard` still writes nothing unsafe.
    @discardableResult
    public func offer(_ text: String) -> Bool {
        let now = clock()
        guard let lastGesture else { return refuse(.noClick) }
        guard now >= lastGesture, now - lastGesture <= Self.window else {
            return refuse(.tooLate)
        }
        guard pasteboard.changeCount == changeCountAtGesture else {
            return refuse(.clipboardChanged)
        }
        let cleaned = TerminalClipboard.clean(text)
        guard !cleaned.isEmpty, cleaned.utf8.count <= TerminalClipboard.maxDecodedBytes else {
            return refuse(.badText)
        }
        self.lastGesture = nil
        lastRefusal = nil
        pasteboard.writePlainText(cleaned)
        written += 1
        onWrite?(cleaned.count)
        return true
    }

    private func refuse(_ reason: Refusal) -> Bool {
        refused += 1
        lastRefusal = reason
        Self.log.info("OSC 52 text refused: \(reason.rawValue, privacy: .public)")
        return false
    }

    /// The quiet note shown under the terminal after a write.
    public static func note(characters: Int) -> String {
        "The agent copied \(characters) character\(characters == 1 ? "" : "s")"
    }
}

/// The decisions of the view's delegate about what the guest may do on the Mac. The guest's
/// output never reaches a link, the window title or the working directory, and never reads the
/// clipboard. It may set the clipboard only through OSC 52 under `TerminalClipboardGate`; SwiftTerm's own clipboard hook is never reached, as the guard removes the OSC.
public enum TerminalGuestPolicy {
    public static let allowsClipboardWrite = true
    public static let allowsClipboardRead = false
    public static let allowsOpeningLinks = false
    public static let allowsTitleChange = false
    public static let allowsHostDirectoryChange = false

    /// The clipboard content the guest may read: never any.
    public static func clipboardRead() -> Data? { nil }
}

/// A connected terminal of one run: the `attachRun` socket with the `TerminalFrame` codec.
/// Output is untrusted and goes through `TerminalOutputGuard`.
public final class TerminalLink: @unchecked Sendable {
    /// The bytes for the terminal screen, standard output and error alike, already guarded.
    /// It ends when the run ends, the socket closes or `close()` is called.
    public let output: AsyncStream<Data>
    /// The texts of the guest's OSC 52 sets that passed `TerminalClipboard`, newest
    /// only. They still need `TerminalClipboardGate` before they reach the Mac's clipboard.
    public let clipboard: AsyncStream<String>

    private let continuation: AsyncStream<Data>.Continuation
    private let clipboardContinuation: AsyncStream<String>.Continuation
    private let descriptor: Int32
    private let handle: FileHandle
    private let writeQueue = DispatchQueue(label: "com.iraven.aviary.terminal-link.write")
    private let lock = NSLock()
    private var closed = false
    private var exit: (code: Int, signal: Int)?

    /// Takes over the client's end of the socket pair. The link closes the handle itself.
    public init(handle: FileHandle) {
        self.handle = handle
        self.descriptor = handle.fileDescriptor
        var on: Int32 = 1
        setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let (stream, continuation) = AsyncStream<Data>.makeStream(
            bufferingPolicy: .unbounded)
        self.output = stream
        self.continuation = continuation
        let (texts, textContinuation) = AsyncStream<String>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        self.clipboard = texts
        self.clipboardContinuation = textContinuation
        let thread = Thread { [self] in readLoop() }
        thread.name = "com.iraven.aviary.terminal-link.read"
        thread.start()
    }

    /// The agent's code and signal once its exit frame came; nil before.
    public var exitStatus: (code: Int, signal: Int)? { lock.withLock { exit } }

    /// Sends keys or pasted text to the agent. Large input goes in frames of the payload limit.
    public func send(_ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + GuestLimits.terminalPayloadBytes, bytes.count)
            write(.data(Array(bytes[offset..<end])))
            offset = end
        }
    }

    public func send(_ data: Data) { send([UInt8](data)) }

    /// Tells the guest the size of the screen. Values outside 1 to 65535 are ignored.
    public func resize(cols: Int, rows: Int) {
        guard GuestLimits.terminalDimension.contains(cols),
            GuestLimits.terminalDimension.contains(rows)
        else { return }
        write(.resize(rows: rows, columns: cols))
    }

    /// Leaves the run's terminal. The run goes on without it.
    public func close() {
        let first = lock.withLock { () -> Bool in
            defer { closed = true }
            return !closed
        }
        if first { shutdown(descriptor, SHUT_RDWR) }
    }

    private func write(_ frame: TerminalFrame) {
        guard let bytes = try? frame.frame(direction: .toGuest).encoded() else { return }
        writeQueue.async { [self] in
            guard !lock.withLock({ closed }) else { return }
            var offset = 0
            while offset < bytes.count {
                let count = bytes[offset...].withUnsafeBytes {
                    Darwin.write(descriptor, $0.baseAddress, $0.count)
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    return
                }
                offset += count
            }
        }
    }

    private func readLoop() {
        var decoder = TerminalFrame.makeDecoder()
        var guardian = TerminalOutputGuard()
        var buffer = [UInt8](repeating: 0, count: GuestLimits.terminalPayloadBytes)
        reading: while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { break }
            var input = buffer[0..<count]
            do {
                while let frame = try decoder.next(from: &input) {
                    switch try TerminalFrame.decode(frame: frame, direction: .fromGuest) {
                    case .data(let bytes), .stderr(let bytes):
                        let safe = guardian.filter(bytes)
                        if !safe.isEmpty { continuation.yield(Data(safe)) }
                        if let text = guardian.takeClipboardText() {
                            clipboardContinuation.yield(text)
                        }
                    case .exit(let code, let signal):
                        lock.withLock { exit = (code, signal) }
                        break reading
                    default:
                        break
                    }
                }
            } catch {
                // A bad frame: the stream can no longer be trusted.
                break reading
            }
        }
        continuation.finish()
        clipboardContinuation.finish()
        lock.withLock { closed = true }
        // The last write on the queue ends before the descriptor goes.
        writeQueue.async { [handle] in try? handle.close() }
    }
}

/// The daemon calls of the Terminal tab. Tests use a fake.
public protocol TerminalClient: Sendable {
    func attachTerminal(runId: String) async throws -> TerminalLink
    func stopRun(_ runId: String) async throws -> RunSummary
    /// Puts a Running run on standby.
    func pauseRun(runId: String) async throws
}

extension LiveDaemonClient: TerminalClient {
    public func attachTerminal(runId: String) async throws -> TerminalLink {
        let handle = try await attachHandle(runId: runId)
        return TerminalLink(handle: handle)
    }
}

/// What the empty area of the Terminal tab says once the run has ended. The app has no player,
/// so a recording is only named by its file, and only when the file is there.
public enum TerminalEndedText {
    public static let title = "This run has ended"

    public static func line(
        _ run: RunSummary, home: URL,
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String {
        let timeline = "The Timeline tab shows what it did."
        // The recording lies beside the run's output folder.
        guard let folder = run.outputFolder else { return timeline }
        let cast = URL(fileURLWithPath: folder).deletingLastPathComponent()
            .appendingPathComponent("terminal.cast").path
        guard exists(cast) else { return timeline }
        return timeline + " Its terminal was recorded in "
            + Formatting.tildePath(cast, home: home) + "."
    }
}

/// Which buttons of the Terminal tab work, from the run's state.
public enum TerminalToolbar {
    /// Play attaches to a run that can be attached. On an ended run it resumes instead
    /// (`playResumes`); on a run that is queued or starting it waits.
    public static func playEnabled(_ state: RunState, attached: Bool) -> Bool {
        attachable(state) && !attached
    }

    /// Whether Play on a run in `state` resumes it: it has ended.
    public static func playResumes(_ state: RunState) -> Bool { !Formatting.isActive(state) }

    /// The label and help of Play for a run in `state`.
    public static func playLabel(_ state: RunState) -> String {
        playResumes(state) ? "Resume the run" : "Attach to the run"
    }

    /// Whether the daemon said a resume of the ended `run` would be refused now. False for a live run and for a summary without the answer (an older
    /// daemon), so Play then works as before and a refusal still shows in the banner.
    public static func resumeRefused(_ run: RunSummary) -> Bool {
        playResumes(run.state) && run.resumeRefusal != nil
    }

    /// The help of Play for `run`: the label, or for a resume the daemon would refuse the
    /// reason in plain words and what to do instead.
    public static func playHelp(_ run: RunSummary) -> String {
        guard resumeRefused(run), let message = run.resumeRefusal else {
            return playLabel(run.state)
        }
        let prefix = "The run \(run.id) cannot be resumed: "
        var why = message.hasPrefix(prefix) ? String(message.dropFirst(prefix.count)) : message
        if !why.hasSuffix(".") { why += "." }
        // A reason that already says what to do needs no second hint.
        let next = why.contains(" instead") ? "" : " Start a new run."
        return "Cannot resume: " + why + next
    }

    public static func stopEnabled(_ state: RunState) -> Bool { Formatting.isActive(state) }

    /// True when the daemon lets a terminal attach: the run is Running or on standby. A run
    /// that is queued or starting has no terminal yet, and the daemon refuses the attach.
    public static func attachable(_ state: RunState) -> Bool {
        state == .running || state == .paused
    }

    /// The identity of the terminal view. It changes with each Play and when the run becomes
    /// attachable, so a tab opened on a run that was still starting gets a new view, which
    /// attaches, the moment the run is Running.
    public static func screenIdentity(generation: Int, state: RunState) -> String {
        "\(generation)-\(attachable(state) ? "live" : "waiting")"
    }

    /// Pause puts a Running run on standby. A run already on standby, or one that
    /// has not started or has ended, cannot be paused.
    public static func pauseEnabled(_ state: RunState) -> Bool { state == .running }

    /// A task is never paused by hand: the daemon refuses it, so the tab has no Pause.
    public static func offersPause(_ run: RunSummary) -> Bool { run.life != .task }

    public static let pauseHelp = "Pause the run"

    /// Whether what is typed can reach the run's program. A run with nobody there has no input.
    public static func takesInput(_ run: RunSummary) -> Bool { run.interaction != .nobody }

    /// The line of a live run that takes no input; nil for every other run.
    public static func taskNote(_ run: RunSummary) -> String? {
        takesInput(run) || !Formatting.isActive(run.state)
            ? nil : "A task: nobody can type here."
    }

    /// The Delete pill's tooltip: only an ended run can be deleted.
    public static func deleteHelp(_ state: RunState) -> String {
        Formatting.isActive(state) ? "Stop the run before you delete it" : "Delete the run"
    }

    /// The state shown in the tab's toolbar: "Paused" for a run on standby, else
    /// nothing, as before.
    public static func stateLabel(_ state: RunState) -> String? {
        state == .paused ? "Paused" : nil
    }

    /// The line under a run on standby. Typing still goes to the agent: the daemon wakes the
    /// run first.
    public static func stateNote(_ state: RunState) -> String? {
        state == .paused ? "Type to wake it." : nil
    }

    /// As above for `run`; nil where typing wakes nothing.
    public static func stateNote(_ run: RunSummary) -> String? {
        takesInput(run) && run.life != .task ? stateNote(run.state) : nil
    }
}

/// The quiet note under a terminal after the guest set the clipboard. It goes after
/// `duration`.
@MainActor @Observable public final class TerminalClipboardNote {
    public static let duration: Duration = .seconds(3)
    public private(set) var text: String?
    @ObservationIgnored private var clearTask: Task<Void, Never>?

    public init() {}

    public func show(characters: Int) {
        text = TerminalClipboardGate.note(characters: characters)
        clearTask?.cancel()
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: Self.duration)
            guard !Task.isCancelled else { return }
            self?.text = nil
        }
    }
}

/// The state of one Terminal tab: attach, detach and stop.
@MainActor @Observable public final class RunTerminalModel {
    public enum Phase: Equatable, Sendable {
        case idle
        case connecting
        case attached
        /// The run's terminal closed. The text says how, when the agent's exit is known.
        case ended(String?)
        case failed(String)
    }

    public private(set) var phase = Phase.idle
    public private(set) var stopError: String?
    public private(set) var pauseError: String?
    public let runId: String
    /// False for a run whose program has no input: keys and sizes then stay here.
    public let takesInput: Bool
    private let client: (any TerminalClient)?
    private var link: TerminalLink?
    private var size: (cols: Int, rows: Int)?
    private var attachTask: Task<Void, Never>?

    public init(runId: String, client: (any TerminalClient)?, takesInput: Bool = true) {
        self.runId = runId
        self.client = client
        self.takesInput = takesInput
    }

    /// True when the app has a daemon to ask.
    public var hasDaemon: Bool { client != nil }

    /// Attaches and hands each chunk of guarded output to `onOutput`. Does nothing when a
    /// terminal is attached or being attached.
    /// The texts the guest sets with OSC 52 go to `onClipboard`, which must pass them
    /// through a `TerminalClipboardGate`; with no `onClipboard` they are dropped.
    public func attach(
        onOutput: @escaping @MainActor (Data) -> Void,
        onClipboard: (@MainActor (String) -> Void)? = nil
    ) {
        guard let client, attachTask == nil else { return }
        phase = .connecting
        let runId = runId
        attachTask = Task { [weak self] in
            do {
                let link = try await client.attachTerminal(runId: runId)
                guard let self, !Task.isCancelled else {
                    link.close()
                    return
                }
                self.link = link
                self.phase = .attached
                // The first resize makes the program redraw.
                if self.takesInput, let size = self.size {
                    link.resize(cols: size.cols, rows: size.rows)
                }
                // The clipboard stream ends with the link, so this task ends too.
                let texts = Task { @MainActor in
                    for await text in link.clipboard { onClipboard?(text) }
                }
                for await data in link.output { onOutput(data) }
                texts.cancel()
                guard !Task.isCancelled else { return }
                self.finish(link)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.attachTask = nil
                self.phase = .failed(Self.text(error))
            }
        }
    }

    /// Leaves the terminal. The run goes on.
    public func detach() {
        attachTask?.cancel()
        attachTask = nil
        link?.close()
        link = nil
        if phase == .attached || phase == .connecting { phase = .idle }
    }

    /// Keys from the person, to the agent.
    public func send(_ bytes: [UInt8]) {
        if takesInput { link?.send(bytes) }
    }

    /// The size of the screen in cells. Kept for the attach, sent now when attached.
    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        size = (cols, rows)
        guard takesInput else { return }
        link?.resize(cols: cols, rows: rows)
    }

    /// Ends the run.
    public func stop() async {
        guard let client else { return }
        stopError = nil
        do { _ = try await client.stopRun(runId) } catch { stopError = Self.text(error) }
    }

    /// Puts the run on standby. The terminal stays attached; the next key wakes it.
    public func pause() async {
        guard let client else { return }
        pauseError = nil
        do { try await client.pauseRun(runId: runId) } catch { pauseError = Self.text(error) }
    }

    private func finish(_ link: TerminalLink) {
        guard self.link === link else { return }
        self.link = nil
        attachTask = nil
        phase = .ended(link.exitStatus.map(Self.exitText))
    }

    static func exitText(_ status: (code: Int, signal: Int)) -> String {
        status.signal == 0
            ? "The agent ended with code \(status.code)."
            : "The agent ended with signal \(status.signal)."
    }

    private static func text(_ error: any Error) -> String {
        ErrorText.plain(error)
    }
}

/// What the scroll wheel does in a terminal, as iTerm2 and Terminal.app do it. Pure,
/// so tests drive it without a window; the view feeds it the event and the terminal's modes.
public enum TerminalScroll {
    /// The highest column or row, counted from 0, that every mouse encoding can carry. The
    /// X10 encoding has one byte for 32 + 1 + the position, so beyond this a report is skipped.
    public static let maxReportPosition = 222

    /// Whether a report at `col` and `row` can be sent in any encoding the program chose.
    public static func reportable(col: Int, row: Int) -> Bool {
        col >= 0 && row >= 0 && col <= maxReportPosition && row <= maxReportPosition
    }

    /// The xterm button values of the wheel in a mouse report.
    public static let wheelUpButton = 64
    public static let wheelDownButton = 65
    /// The most lines one wheel event moves. A fast flick is held to this.
    public static let maxLinesPerEvent = 50

    public enum Action: Equatable, Sendable {
        /// Nothing yet: the movement is less than a line.
        case none
        /// Mouse reporting is on: send `count` wheel reports with these button flags.
        case report(buttonFlags: Int, count: Int)
        /// The alternate screen without mouse reporting: send these arrow keys.
        case keys([UInt8])
        /// Move the scrollback; positive is up, towards older lines.
        case scrollback(lines: Int)
    }

    /// The modifier bits of a mouse report, as xterm adds them to the button value.
    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let shift = Modifiers(rawValue: 4)
        public static let meta = Modifiers(rawValue: 8)
        public static let control = Modifiers(rawValue: 16)
    }

    /// Whole lines from one event's vertical delta, positive up. A precise delta (a trackpad)
    /// is in points and is divided by `lineHeight`; a wheel's delta is in lines. What is left of
    /// a line stays in `remainder` for the next event.
    public static func lines(
        deltaY: Double, precise: Bool, lineHeight: Double, remainder: inout Double
    ) -> Int {
        guard deltaY.isFinite else { return 0 }
        let step = precise ? deltaY / max(lineHeight, 1) : deltaY
        // A change of direction drops what was left of the other way.
        if remainder != 0, (remainder > 0) != (step > 0) { remainder = 0 }
        remainder += step
        let whole = remainder.rounded(.towardZero)
        remainder -= whole
        return Int(max(-Double(maxLinesPerEvent), min(Double(maxLinesPerEvent), whole)))
    }

    /// The action for `lines` (positive up) in a terminal with these modes. `mouseReporting` is
    /// true when the program asked for mouse events and the view passes them on.
    public static func action(
        lines: Int, mouseReporting: Bool, alternateScreen: Bool, applicationCursor: Bool,
        modifiers: Modifiers = [], sendsModifiers: Bool = true
    ) -> Action {
        guard lines != 0 else { return .none }
        let count = min(abs(lines), maxLinesPerEvent)
        if mouseReporting {
            var flags = lines > 0 ? wheelUpButton : wheelDownButton
            if sendsModifiers { flags |= modifiers.rawValue }
            return .report(buttonFlags: flags, count: count)
        }
        if alternateScreen {
            let final: UInt8 = lines > 0 ? 0x41 : 0x42  // A up, B down
            let key: [UInt8] = applicationCursor ? [0x1B, 0x4F, final] : [0x1B, 0x5B, final]
            return .keys(Array([[UInt8]](repeating: key, count: count).joined()))
        }
        return .scrollback(lines: lines > 0 ? count : -count)
    }
}
