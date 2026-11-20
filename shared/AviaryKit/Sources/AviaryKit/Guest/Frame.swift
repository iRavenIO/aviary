import Foundation

/// One frame of the vsock protocol (spec 14.3): a 4-byte big-endian length, a 1-byte type, then
/// the payload, at most 1 MiB (spec 7.7).
///
/// Spec is silent: whether the length counts the type byte. Here it counts the payload only, so
/// a frame on the wire is `5 + length` bytes.
public struct Frame: Sendable, Equatable, Hashable {
    /// The largest payload in bytes: 1 MiB (spec 7.7, 14.3).
    public static let maxPayloadLength = 1 << 20
    /// The length field (4 bytes) and the type byte.
    public static let headerLength = 5

    public let type: UInt8
    public let payload: [UInt8]

    /// A frame. Throws when the payload is longer than `maxPayloadLength`.
    public init(type: UInt8, payload: [UInt8]) throws(AviaryError) {
        guard payload.count <= Frame.maxPayloadLength else {
            throw GuestWireError.frameTooLong(payload.count)
        }
        self.type = type
        self.payload = payload
    }

    /// The frame's bytes on the wire.
    public func encoded() -> [UInt8] {
        let length = UInt32(payload.count)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Frame.headerLength + payload.count)
        bytes.append(UInt8(truncatingIfNeeded: length >> 24))
        bytes.append(UInt8(truncatingIfNeeded: length >> 16))
        bytes.append(UInt8(truncatingIfNeeded: length >> 8))
        bytes.append(UInt8(truncatingIfNeeded: length))
        bytes.append(type)
        bytes.append(contentsOf: payload)
        return bytes
    }
}

/// Frame types of the control channel (port 1020) and the events channel (port 1022).
///
/// Spec is silent: spec 14.3 gives frame types for the terminal channel only. On the control and
/// events channels every frame carries one JSON message as UTF-8, with type 0x01. Any other type
/// on those channels is refused.
public enum MessageFrameType {
    /// One JSON message.
    public static let json: UInt8 = 0x01
    /// The types a control or events channel accepts.
    public static let allowed: Set<UInt8> = [json]
}

/// An incremental frame decoder for one channel.
///
/// It holds at most one frame: the bytes of the frame being read and nothing else. Bytes after
/// the end of that frame stay in the caller's input until the next call. The length field is
/// checked against the limit before any payload memory is reserved. After an error the decoder
/// refuses every later call, since the stream can no longer be trusted (spec 6.2 B1).
public struct FrameDecoder: Sendable {
    private let allowedTypes: Set<UInt8>
    private let maxPayloadLength: Int
    private var header: [UInt8] = []
    private var frameType: UInt8 = 0
    private var expectedLength = 0
    private var payload: [UInt8] = []
    private var readingPayload = false
    private var failure: AviaryError?

    /// A decoder that accepts only `allowedTypes` and payloads of at most `maxPayloadLength`
    /// bytes. A limit above `Frame.maxPayloadLength` is lowered to it.
    public init(
        allowedTypes: Set<UInt8> = MessageFrameType.allowed,
        maxPayloadLength: Int = Frame.maxPayloadLength
    ) {
        self.allowedTypes = allowedTypes
        self.maxPayloadLength = max(0, min(maxPayloadLength, Frame.maxPayloadLength))
        header.reserveCapacity(Frame.headerLength)
    }

    /// The number of bytes of the current, unfinished frame the decoder holds.
    public var bufferedByteCount: Int {
        readingPayload ? Frame.headerLength + payload.count : header.count
    }

    /// True when the decoder holds part of a frame.
    public var hasPartialFrame: Bool { bufferedByteCount > 0 }

    /// Takes bytes from the front of `input` until one frame is complete, and returns it. The
    /// bytes after that frame stay in `input`. Returns `nil` only once `input` is empty and no
    /// frame is complete.
    public mutating func next(from input: inout ArraySlice<UInt8>) throws(AviaryError) -> Frame? {
        if let failure { throw failure }
        do {
            return try step(&input)
        } catch {
            failure = error
            throw error
        }
    }

    /// Call at the end of the stream. Throws when a frame was cut short.
    public func finish() throws(AviaryError) {
        if let failure { throw failure }
        if hasPartialFrame {
            throw GuestWireError.frameCutShort(held: bufferedByteCount)
        }
    }

    /// Every frame of a complete byte buffer. Throws on the first bad frame and when the buffer
    /// ends inside a frame.
    public static func decodeAll(
        _ bytes: [UInt8],
        allowedTypes: Set<UInt8> = MessageFrameType.allowed
    ) throws(AviaryError) -> [Frame] {
        var decoder = FrameDecoder(allowedTypes: allowedTypes)
        var input = bytes[...]
        var frames: [Frame] = []
        while let frame = try decoder.next(from: &input) {
            frames.append(frame)
        }
        try decoder.finish()
        return frames
    }

    private mutating func step(_ input: inout ArraySlice<UInt8>) throws(AviaryError) -> Frame? {
        // A frame with an empty payload completes in the same pass that reads its header.
        while !input.isEmpty {
            if !readingPayload {
                let take = min(Frame.headerLength - header.count, input.count)
                header.append(contentsOf: input.prefix(take))
                input.removeFirst(take)
                guard header.count == Frame.headerLength else { return nil }
                try startPayload()
            }
            let take = min(expectedLength - payload.count, input.count)
            payload.append(contentsOf: input.prefix(take))
            input.removeFirst(take)
            if payload.count == expectedLength {
                let frame = try Frame(type: frameType, payload: payload)
                reset()
                return frame
            }
        }
        return nil
    }

    private mutating func startPayload() throws(AviaryError) {
        let length =
            UInt32(header[0]) << 24 | UInt32(header[1]) << 16 | UInt32(header[2]) << 8
            | UInt32(header[3])
        // UInt32 always fits in Int on the 64-bit platforms Aviary runs on.
        guard UInt64(length) <= UInt64(maxPayloadLength) else {
            throw GuestWireError.frameTooLong(Int(length))
        }
        guard allowedTypes.contains(header[4]) else {
            throw GuestWireError.unknownFrameType(header[4])
        }
        frameType = header[4]
        expectedLength = Int(length)
        payload = []
        payload.reserveCapacity(expectedLength)
        readingPayload = true
    }

    private mutating func reset() {
        header.removeAll(keepingCapacity: true)
        payload = []
        expectedLength = 0
        frameType = 0
        readingPayload = false
    }
}

/// The errors of the vsock wire format. Each one is an `AviaryError`.
///
/// Spec is silent: the error code for a refused frame or message. Every refusal uses
/// `invalidState`, with a message that names what was wrong, so the channel's owner can record
/// it and close the channel.
enum GuestWireError {
    static func refused(_ detail: String) -> AviaryError {
        AviaryError(.invalidState, message: "Refused a vsock frame: \(detail).")
    }

    static func frameTooLong(_ length: Int) -> AviaryError {
        refused("the payload is \(length) bytes, more than the limit of \(Frame.maxPayloadLength)")
    }

    static func frameCutShort(held: Int) -> AviaryError {
        refused("the stream ended inside a frame after \(held) bytes")
    }

    static func unknownFrameType(_ type: UInt8) -> AviaryError {
        refused("unknown frame type 0x\(String(type, radix: 16))")
    }

    static func message(_ context: String, _ detail: String) -> AviaryError {
        AviaryError(.invalidState, message: "Refused a vsock message (\(context)): \(detail).")
    }
}
