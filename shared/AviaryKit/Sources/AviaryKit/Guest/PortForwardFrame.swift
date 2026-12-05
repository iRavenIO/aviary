/// The frames of the forward channel, guest port 1018 (ruling M1 of M5 wave 13, protocol 5).
///
/// Each host connection on the port is one forwarded TCP connection. The host sends one open
/// frame that names the guest TCP port; the guest answers with ready once it has dialled
/// `127.0.0.1:<port>` inside the VM, or with refused and a reason byte, and closes. After ready
/// both sides carry the raw bytes of the TCP connection, unframed, until either side closes.
///
/// The frames use the header of every vsock frame: a 4-byte big-endian payload length, then the
/// type byte, then the payload.
///
///     open     host to guest   length 4, type 0x01, the guest port, 4 bytes big-endian
///     ready    guest to host   length 0, type 0x02
///     refused  guest to host   length 1, type 0x03, one reason byte
///
/// Spec is silent: the whole framing. Mirror of `guest/linux/internal/proto/forward.go`;
/// `tests/fixtures/vsock/forward/frames.json` holds the bytes both sides check.
public enum PortForwardFrame {
    public static let openType: UInt8 = 0x01
    public static let readyType: UInt8 = 0x02
    public static let refusedType: UInt8 = 0x03
    /// The payload length of the open frame.
    public static let openPayload = 4
    /// The payload length of the refused frame.
    public static let refusedPayload = 1
    /// The length field and the type byte.
    public static let headerLength = 5

    /// The reason byte of a refused frame.
    public enum Refusal: UInt8, Sendable, CaseIterable {
        /// The port is not in the run's `forwardPorts`.
        case notForwarded = 1
        /// Nothing answered on `127.0.0.1:<port>` in the VM.
        case dialFailed = 2
        /// The run has the most forwarded connections open in the guest.
        case full = 3
        /// No run is configured yet, or the run is ending.
        case notReady = 4
        /// The open frame was refused.
        case malformed = 5
    }

    /// The guest's answer to an open frame.
    public enum Answer: Sendable, Equatable {
        case ready
        /// The reason byte as sent; an unknown value is kept as it is.
        case refused(UInt8)
    }

    private static func header(_ length: Int, _ type: UInt8) -> [UInt8] {
        let n = UInt32(length)
        return [
            UInt8(n >> 24), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF), type,
        ]
    }

    /// The open frame for `port`. Throws for a port outside 1 to 65535: the host never asks the
    /// guest for one.
    public static func open(port: Int) throws(AviaryError) -> [UInt8] {
        guard ConfigureRun.forwardPortRange.contains(port) else {
            throw refused("the guest port \(port) is outside 1 to 65535")
        }
        let p = UInt32(port)
        return header(openPayload, openType)
            + [UInt8(p >> 24), UInt8((p >> 16) & 0xFF), UInt8((p >> 8) & 0xFF), UInt8(p & 0xFF)]
    }

    /// The ready frame (the guest's; for tests and fakes).
    public static var ready: [UInt8] { header(0, readyType) }

    /// The refused frame with `reason` (the guest's; for tests and fakes).
    public static func refusedFrame(_ reason: UInt8) -> [UInt8] {
        header(refusedPayload, refusedType) + [reason]
    }

    private static func length(_ bytes: [UInt8]) -> UInt32 {
        bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    /// The port of one whole open frame, read as the guest reads it: the type, then the length,
    /// then the range. For the tests that bind the two sides.
    public static func decodeOpen(_ bytes: [UInt8]) throws(AviaryError) -> Int {
        guard bytes.count >= headerLength else { throw refused("the open frame is cut short") }
        guard bytes[4] == openType else { throw refused("the frame type \(bytes[4]) is not open") }
        guard length(bytes) == UInt32(openPayload) else {
            throw refused("the open frame's payload is \(length(bytes)) bytes, not \(openPayload)")
        }
        guard bytes.count == headerLength + openPayload else {
            throw refused("the open frame is cut short")
        }
        let port = Int(length(Array(bytes[headerLength...])))
        guard ConfigureRun.forwardPortRange.contains(port) else {
            throw refused("the open frame's port \(port) is outside 1 to 65535")
        }
        return port
    }

    /// How many payload bytes follow the answer's `header` (5 bytes): 0 for ready, 1 for
    /// refused. Throws for anything else, before more is read.
    public static func answerPayloadLength(header: [UInt8]) throws(AviaryError) -> Int {
        guard header.count == headerLength else { throw refused("the answer is cut short") }
        switch (header[4], length(header)) {
        case (readyType, 0): return 0
        case (refusedType, UInt32(refusedPayload)): return refusedPayload
        default:
            throw refused("not a forward answer: type \(header[4]), length \(length(header))")
        }
    }

    /// The answer of a whole answer frame.
    public static func decodeAnswer(_ bytes: [UInt8]) throws(AviaryError) -> Answer {
        let payload = try answerPayloadLength(header: Array(bytes.prefix(headerLength)))
        guard bytes.count == headerLength + payload else {
            throw refused("the answer is \(bytes.count) bytes, not \(headerLength + payload)")
        }
        return payload == 0 ? .ready : .refused(bytes[headerLength])
    }

    /// Plain words for a refusal, for the daemon's log. Names nothing of the connection.
    public static func words(_ reason: UInt8) -> String {
        switch Refusal(rawValue: reason) {
        case .notForwarded: return "the port is not forwarded for this run"
        case .dialFailed: return "nothing listens on the port in the VM"
        case .full: return "the run has the most forwarded connections open"
        case .notReady: return "the run is not ready or is ending"
        case .malformed: return "the guest refused the open frame"
        case nil: return "the guest refused it with reason \(reason)"
        }
    }

    private static func refused(_ detail: String) -> AviaryError {
        AviaryError(.invalidState, message: "Refused a port forward frame: \(detail).")
    }
}
