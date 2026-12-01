import Foundation

// The frames of the terminal channel (port 1021, spec 14.3, amendment B1; plan section 3).
//
// They use the frame format of `Frame`: a 4-byte big-endian length, a 1-byte type, then the
// payload. On this channel the payload is at most `GuestLimits.terminalPayloadBytes` and the
// type is one of the six below. The client's socket carries the same frames. A frame of another
// type, of a wrong length or in the wrong direction is an error; the channel is then closed and
// the run fails. It is never skipped. The fixtures in `tests/fixtures/vsock/` bind the Swift and
// Go sides.

/// The frame types of the terminal channel.
public enum TerminalFrameType {
    /// Bytes to the agent's input, or from its terminal or its stdout.
    public static let data: UInt8 = 0x01
    /// Rows and columns, to the guest.
    public static let resize: UInt8 = 0x02
    /// One signal number, to the guest.
    public static let signal: UInt8 = 0x03
    /// Code and signal, from the guest.
    public static let exit: UInt8 = 0x04
    /// The end of the agent's input, to the guest.
    public static let endOfInput: UInt8 = 0x05
    /// Bytes of the agent's stderr when stderr is a pipe (B1), from the guest.
    public static let stderr: UInt8 = 0x06

    /// The types the channel accepts.
    public static let allowed: Set<UInt8> = [data, resize, signal, exit, endOfInput, stderr]
}

/// The way a terminal frame travels.
public enum TerminalDirection: Sendable, Equatable, Hashable {
    /// From the host or the client to the guest.
    case toGuest
    /// From the guest to the host.
    case fromGuest
}

/// One frame of the terminal channel, typed.
public enum TerminalFrame: Sendable, Equatable, Hashable {
    /// Both ways. At most `GuestLimits.terminalPayloadBytes` bytes.
    case data([UInt8])
    /// To the guest.
    case resize(rows: Int, columns: Int)
    /// To the guest. `KILL` is not carried here: the control channel's `signal` sends it.
    case signal(RunSignal)
    /// From the guest.
    case exit(code: Int, signal: Int)
    /// To the guest.
    case endOfInput
    /// From the guest. At most `GuestLimits.terminalPayloadBytes` bytes.
    case stderr([UInt8])

    /// The frame type byte.
    public var type: UInt8 {
        switch self {
        case .data: TerminalFrameType.data
        case .resize: TerminalFrameType.resize
        case .signal: TerminalFrameType.signal
        case .exit: TerminalFrameType.exit
        case .endOfInput: TerminalFrameType.endOfInput
        case .stderr: TerminalFrameType.stderr
        }
    }

    /// True when a frame of this kind may travel in `direction`.
    public func isAllowed(_ direction: TerminalDirection) -> Bool {
        switch (self, direction) {
        case (.data, _): true
        case (.resize, .toGuest), (.signal, .toGuest), (.endOfInput, .toGuest): true
        case (.exit, .fromGuest), (.stderr, .fromGuest): true
        default: false
        }
    }

    /// A decoder for this channel's byte stream: the six types, payloads up to the limit.
    public static func makeDecoder() -> FrameDecoder {
        FrameDecoder(
            allowedTypes: TerminalFrameType.allowed,
            maxPayloadLength: GuestLimits.terminalPayloadBytes)
    }

    /// Reads one frame that travels in `direction`. Throws for a type that may not travel that
    /// way, a payload of the wrong length and a value out of range.
    public static func decode(
        frame: Frame, direction: TerminalDirection
    ) throws(AviaryError) -> TerminalFrame {
        let payload = frame.payload
        let result: TerminalFrame
        switch frame.type {
        case TerminalFrameType.data:
            try requireBytes(payload, "data")
            result = .data(payload)
        case TerminalFrameType.resize:
            try requireLength(payload, 4, "resize")
            let rows = Int(payload[0]) << 8 | Int(payload[1])
            let columns = Int(payload[2]) << 8 | Int(payload[3])
            result = .resize(rows: rows, columns: columns)
        case TerminalFrameType.signal:
            try requireLength(payload, 1, "signal")
            guard let signal = RunSignal(number: payload[0]), signal != .kill else {
                throw GuestWireError.message(
                    context, "signal frame: \(payload[0]) is not 1, 2, 3 or 15")
            }
            result = .signal(signal)
        case TerminalFrameType.exit:
            try requireLength(payload, 8, "exit")
            result = .exit(code: word(payload, 0), signal: word(payload, 4))
        case TerminalFrameType.endOfInput:
            try requireLength(payload, 0, "end of input")
            result = .endOfInput
        case TerminalFrameType.stderr:
            try requireBytes(payload, "stderr")
            result = .stderr(payload)
        default:
            throw GuestWireError.unknownFrameType(frame.type)
        }
        try result.validate()
        guard result.isAllowed(direction) else {
            throw GuestWireError.message(
                context,
                "a \(result.name) frame may not travel \(direction == .toGuest ? "to" : "from") "
                    + "the guest")
        }
        return result
    }

    /// The frame, for a frame that travels in `direction`. Throws when a value is out of range
    /// or the frame may not travel that way.
    public func frame(direction: TerminalDirection) throws(AviaryError) -> Frame {
        try validate()
        guard isAllowed(direction) else {
            throw GuestWireError.message(
                Self.context,
                "a \(name) frame may not travel \(direction == .toGuest ? "to" : "from") the guest")
        }
        var payload: [UInt8] = []
        switch self {
        case .data(let bytes), .stderr(let bytes):
            payload = bytes
        case .resize(let rows, let columns):
            payload = [
                UInt8(rows >> 8), UInt8(rows & 0xFF), UInt8(columns >> 8), UInt8(columns & 0xFF),
            ]
        case .signal(let signal):
            payload = [signal.number]
        case .exit(let code, let signal):
            payload = Self.bytes(code) + Self.bytes(signal)
        case .endOfInput:
            break
        }
        return try Frame(type: type, payload: payload)
    }

    /// Throws when a value breaks the limits of `GuestLimits`.
    public func validate() throws(AviaryError) {
        let check = WireCheck(context: "\(Self.context), \(name)")
        switch self {
        case .data(let bytes), .stderr(let bytes):
            try Self.requireBytes(bytes, name)
        case .resize(let rows, let columns):
            try check.integer(rows, "rows", GuestLimits.terminalDimension)
            try check.integer(columns, "columns", GuestLimits.terminalDimension)
        case .signal(let signal):
            guard signal != .kill else {
                throw GuestWireError.message(
                    Self.context, "signal frame: KILL goes by the control channel")
            }
        case .exit(let code, let signal):
            try check.integer(code, "code", GuestLimits.agentExitCode)
            try check.integer(signal, "signal", GuestLimits.agentSignal)
        case .endOfInput:
            break
        }
    }

    static let context = "terminal"

    private var name: String {
        switch self {
        case .data: "data"
        case .resize: "resize"
        case .signal: "signal"
        case .exit: "exit"
        case .endOfInput: "end of input"
        case .stderr: "stderr"
        }
    }

    private static func requireBytes(_ payload: [UInt8], _ name: String) throws(AviaryError) {
        guard payload.count <= GuestLimits.terminalPayloadBytes else {
            throw GuestWireError.message(
                context,
                "\(name) frame: \(payload.count) bytes, more than \(GuestLimits.terminalPayloadBytes)"
            )
        }
    }

    private static func requireLength(
        _ payload: [UInt8], _ length: Int, _ name: String
    ) throws(AviaryError) {
        guard payload.count == length else {
            throw GuestWireError.message(
                context, "\(name) frame: \(payload.count) bytes, not \(length)")
        }
    }

    private static func word(_ payload: [UInt8], _ offset: Int) -> Int {
        Int(payload[offset]) << 24 | Int(payload[offset + 1]) << 16
            | Int(payload[offset + 2]) << 8 | Int(payload[offset + 3])
    }

    private static func bytes(_ value: Int) -> [UInt8] {
        [
            UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
            UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value),
        ]
    }
}
