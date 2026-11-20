import Foundation

// The events channel of spec 14.3, port 1022 where the spec says 1026 (amendment A1).
//
// The guest sends events, each with a sequence number. The host answers with acknowledgements,
// every 64 messages or every 100 ms (spec 14.3; task 13 does the timing). In M1 the only event is
// build step output. Sensor events and hook events are later milestones and guest metrics are
// not in M1 (amendment C2, plan ruling Q10), so every other event type is refused as unknown.
// Frames and JSON follow the same rules as the control channel.

/// Which output stream of a build step a `stepOutput` event carries.
public enum StepOutputStream: String, Sendable, CaseIterable, Hashable {
    case stdout
    case stderr
}

/// A piece of a build step's output (spec 8.4 step 5, 14.5).
public struct StepOutput: Sendable, Equatable, Hashable {
    /// The `index` of the `provisionStep` that wrote it.
    public var index: Int
    public var stream: StepOutputStream
    /// The raw output bytes. On the wire they are standard base64 with padding (RFC 4648),
    /// since JSON cannot hold bytes. Spec is silent on the encoding and the chunk size.
    public var data: [UInt8]

    public init(index: Int, stream: StepOutputStream, data: [UInt8]) {
        self.index = index
        self.stream = stream
        self.data = data
    }
}

/// What one event carries.
public enum GuestEventBody: Sendable, Equatable, Hashable {
    case stepOutput(StepOutput)

    /// The value of the `type` member.
    public var typeName: String {
        switch self {
        case .stepOutput: "stepOutput"
        }
    }
}

/// One event from the guest, with its sequence number.
public struct GuestEventMessage: Sendable, Equatable, Hashable {
    /// Spec is silent: sequence numbers start at 1 and rise by 1 per event, so that an
    /// acknowledgement of 0 means nothing was received yet.
    public var sequence: Int
    public var body: GuestEventBody

    public init(sequence: Int, body: GuestEventBody) {
        self.sequence = sequence
        self.body = body
    }
}

/// The host's acknowledgement on the events channel. Message type `ack`.
public struct EventAcknowledgement: Sendable, Equatable, Hashable {
    /// Spec is silent: an acknowledgement is cumulative. It confirms every event with a sequence
    /// number up to and including this one.
    public var sequence: Int

    public init(sequence: Int) {
        self.sequence = sequence
    }
}

extension GuestEventMessage: GuestWireMessage {
    static let context = "events, guest to host"

    public static func decode(payload: [UInt8]) throws(AviaryError) -> GuestEventMessage {
        let (type, members) = try WireJSON.message(payload, context: context)
        let message: GuestEventMessage
        switch type {
        case "stepOutput":
            let f = try WireFields(
                members, type, keys: ["sequence", "index", "stream", "data"])
            let streamName = try f.string("stream")
            guard let stream = StepOutputStream(rawValue: streamName) else {
                throw GuestWireError.message(
                    type, "unknown stream \(WireJSON.quoted(streamName))")
            }
            message = GuestEventMessage(
                sequence: try f.integer("sequence"),
                body: .stepOutput(
                    StepOutput(
                        index: try f.integer("index"),
                        stream: stream,
                        data: try base64(f.string("data"), context: type))))
        default:
            throw WireJSON.unknownType(type, context: context)
        }
        try message.validate()
        return message
    }

    public func payload() throws(AviaryError) -> [UInt8] {
        try validate()
        var members: [String: JSONValue] = [
            "type": .string(body.typeName),
            "sequence": WireJSON.integer(sequence),
        ]
        switch body {
        case .stepOutput(let output):
            members["index"] = WireJSON.integer(output.index)
            members["stream"] = .string(output.stream.rawValue)
            members["data"] = .string(Data(output.data).base64EncodedString())
        }
        return try WireJSON.encode(.object(members))
    }

    /// Throws when a field breaks the schema or a limit of `GuestLimits`.
    public func validate() throws(AviaryError) {
        let check = WireCheck(context: "\(Self.context), \(body.typeName)")
        try check.integer(sequence, "sequence", 1...GuestLimits.maxSafeInteger)
        switch body {
        case .stepOutput(let output):
            try check.integer(output.index, "index", GuestLimits.stepIndex)
            // Spec is silent: an empty chunk carries nothing, so it is refused.
            guard !output.data.isEmpty, output.data.count <= GuestLimits.stepOutputBytes else {
                throw GuestWireError.message(
                    check.context,
                    "\"data\" is \(output.data.count) bytes, outside 1 to "
                        + "\(GuestLimits.stepOutputBytes)")
            }
        }
    }

    /// Strict base64: the standard alphabet with padding, no line breaks, and only the one
    /// spelling the encoder writes, so the Swift and Go sides read the same bytes.
    private static func base64(_ text: String, context: String) throws(AviaryError) -> [UInt8] {
        let longest = (GuestLimits.stepOutputBytes + 2) / 3 * 4
        guard text.utf8.count <= longest else {
            throw GuestWireError.message(context, "\"data\" is longer than \(longest) characters")
        }
        guard let data = Data(base64Encoded: text), data.base64EncodedString() == text else {
            throw GuestWireError.message(context, "\"data\" is not canonical base64")
        }
        return [UInt8](data)
    }
}

extension EventAcknowledgement: GuestWireMessage {
    static let context = "events, host to guest"

    public static func decode(payload: [UInt8]) throws(AviaryError) -> EventAcknowledgement {
        let (type, members) = try WireJSON.message(payload, context: context)
        guard type == "ack" else { throw WireJSON.unknownType(type, context: context) }
        let f = try WireFields(members, type, keys: ["sequence"])
        let message = EventAcknowledgement(sequence: try f.integer("sequence"))
        try message.validate()
        return message
    }

    public func payload() throws(AviaryError) -> [UInt8] {
        try validate()
        return try WireJSON.encode(
            .object(["type": .string("ack"), "sequence": WireJSON.integer(sequence)]))
    }

    /// Throws when the sequence number is out of range.
    public func validate() throws(AviaryError) {
        try WireCheck(context: "\(Self.context), ack")
            .integer(sequence, "sequence", 0...GuestLimits.maxSafeInteger)
    }
}
