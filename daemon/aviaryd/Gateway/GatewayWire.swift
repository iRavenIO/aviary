import AviaryCredentials
import AviaryKit
import Darwin
import Foundation
import Security
import Synchronization

// The Swift side of the wire between aviaryd and the gateway helpers. The source of truth is `gateway/internal/wire`: a frame is a 4-byte
// big-endian length and that many bytes of JSON, one envelope `{"version","type","body"}`.
//
// aviaryd writes control messages and reads records. A helper parses guest bytes and may be
// compromised, so every record is untrusted data: the decoder refuses unknown types, types of
// the control channel, unknown fields, duplicate keys, null, wrong JSON types, integers with a
// fraction or exponent, nesting deeper than `maxDepth`, invalid UTF-8, trailing bytes and any
// field outside the limits of `limits.go`. Error texts name the field and the rule, never a
// value, so a secret inside a bad frame cannot reach a log line through an error.

/// The limits of the wire, the same numbers as `gateway/internal/wire/limits.go`.
public enum GatewayWire {
    /// The only envelope version.
    public static let version = 1
    /// The size of the length prefix.
    public static let headerBytes = 4
    /// The largest payload of one frame (1 MiB).
    public static let maxFrameBytes = 1 << 20
    /// The deepest nesting of objects and arrays in one frame (`strict.go`).
    public static let maxDepth = 10

    public static let maxIdentifierBytes = 64
    public static let maxRuleNameBytes = 256
    public static let maxHostBytes = 253
    public static let maxAddressBytes = 45
    public static let maxCIDRBytes = 49
    public static let maxMethodBytes = 16
    public static let maxPathBytes = 8192
    public static let maxALPNBytes = 255
    public static let maxReasonBytes = 1024
    /// The limits of the `event` and `capture` records (`limits.go`).
    public static let maxEventSummaryScalars = 200
    public static let maxEventTextBytes = 64 << 10
    public static let maxEventAttrs = 32
    public static let maxAttrKeyBytes = 64
    public static let maxAttrValueBytes = 1024
    public static let maxToolUseIDBytes = 128
    /// One capture chunk's data (64 KiB). A part has any number of chunks.
    public static let maxCaptureChunkBytes = 64 << 10
    /// The form of the `capture` record (`wire.CaptureVersion`). Any other is refused.
    public static let captureVersion: Int64 = 2
    /// The SHA-384 of a whole part, in lowercase hex, on its last chunk.
    public static let captureDigestHexBytes = 96
    public static let maxDropKindBytes = 64
    public static let maxHeaderNameBytes = 64
    public static let maxPrefixBytes = 32
    public static let maxPlaceholderBytes = 128
    public static let minPlaceholderBytes = 16
    public static let maxCredentialBytes = 16384
    public static let maxCertificateBytes = 16384

    public static let maxNames = 4096
    public static let maxRules = 1024
    /// The most Mac loopback ports of mode `agent-mcp`, as the Go `wire.MaxLoopbackPorts`.
    public static let maxLoopbackPorts = 32
    /// The lowest Mac loopback port, as the Go `policy.MinLoopbackPort`.
    public static let minLoopbackPort = 1024
    /// The reserved start of the loopback forward's rule ids, as the Go
    /// `policy.LoopbackRulePrefix`. No rule of the config or the agent may use it.
    public static let loopbackRulePrefix = "mac-loopback-"
    public static let maxDenyEntries = 1024
    public static let maxBypassEntries = 1024
    public static let maxRanges = 256
    public static let maxMethods = 16
    public static let maxPaths = 256
    public static let maxCredentials = 32
    public static let maxCredentialHosts = 32
    /// The most ranges one `block-ranges` frame holds. A full frame at the longest
    /// text stays near 600 KiB, under `maxFrameBytes`.
    public static let maxBlockRangesPerFrame = 4096
    /// The most firewall ranges of one run, in all.
    public static let maxBlockRanges = 200_000
    /// The most `block-ranges` frames of one run.
    public static let maxBlockParts =
        (maxBlockRanges + maxBlockRangesPerFrame - 1) / maxBlockRangesPerFrame
    public static let maxDropCounters = 64

    /// The largest integer every JSON reader keeps exact (2^53 - 1).
    public static let maxSafeInteger: Int64 = (1 << 53) - 1

    /// A rate limit per run. Spec is silent and `limits.go` has no number: a
    /// starting value. The records of all three helpers of a run share one budget of
    /// `recordsPerSecond` frames and `recordBytesPerSecond` bytes, with a burst of
    /// `recordBurst` frames and `recordByteBurst` bytes. A helper over the budget is not
    /// refused: aviaryd reads its channel more slowly, so the helper waits on a full socket
    /// and aviaryd spends no more than the budget on it. No record is dropped.
    public static let recordsPerSecond = 2000.0
    public static let recordBurst = 4000.0
    public static let recordBytesPerSecond = 16.0 * 1024 * 1024
    public static let recordByteBurst = 4.0 * 1024 * 1024

    /// The common name prefix of a run CA (`gateway/internal/ca`).
    public static let caCommonNamePrefix = "Aviary Run "
}

/// A refusal of the wire. `detail` names the field path and the rule, never a value.
public struct GatewayWireError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Kind: Sendable, Equatable {
        /// A frame of zero bytes.
        case emptyFrame
        /// A frame over `GatewayWire.maxFrameBytes`.
        case frameTooLarge
        /// The stream ended inside a frame.
        case truncated
        /// The JSON does not match the schema of its type.
        case schema
        /// A field is outside its limits or its form.
        case invalid
        /// A type the wire does not know.
        case unknownType
        /// A control message read on a record channel.
        case wrongChannel
        /// A record this helper never sends, or a second CA certificate.
        case notFromThisHelper
    }

    public let kind: Kind
    public let detail: String

    public init(_ kind: Kind, _ detail: String) {
        self.kind = kind
        self.detail = detail
    }

    public var description: String {
        switch kind {
        case .emptyFrame: return "zero-length frame refused"
        case .frameTooLarge: return "frame larger than 1 MiB refused"
        case .truncated: return "truncated frame"
        case .schema: return "frame does not match the schema: \(detail)"
        case .invalid: return "message refused: \(detail)"
        case .unknownType: return "unknown message type"
        case .wrongChannel: return "message type not allowed on this channel"
        case .notFromThisHelper: return "record not allowed from this helper: \(detail)"
        }
    }
}

// MARK: Helpers

/// The three helpers of a run's gateway, in their start order.
public enum GatewayHelper: String, Sendable, CaseIterable, Hashable {
    case netstack = "av-netstack"
    case proxy = "av-proxy"
    case injector = "av-injector"

    /// The binary's name in the helpers folder.
    public var name: String { rawValue }

    /// The sandbox profile's file name in the sandbox folder.
    public var profileName: String {
        switch self {
        case .netstack: return "netstack.sb"
        case .proxy: return "proxy.sb"
        case .injector: return "injector.sb"
        }
    }

    /// The record types this helper sends (`gateway/cmd/*/main.go`). Any other is refused.
    public var recordTypes: Set<String> {
        switch self {
        case .netstack: return ["connection", "drop-counters"]
        case .proxy:
            return [
                "ca-certificate", "connection", "exchange", "alert", "event", "capture",
                "ssh-stream", "ssh-session", "model-call-limit", "model-gateway-ceiling",
            ]
        case .injector:
            return ["connection", "alert", "browser-cookie-seen", "key-question", "key-use"]
        }
    }
}

// MARK: Control messages

/// `run.network.mode`.
public enum GatewayMode: String, Sendable, Equatable {
    case allowlist
    case open
    /// Only the agent's own rules hold, and the DNS answers only their hosts.
    case blocked
    /// `blocked` plus the rules of the run's MCP servers and the forwards to the
    /// Mac's loopback that the control message lists.
    case agentMcp = "agent-mcp"
}

/// What `av-proxy` must know of a rule whose host is a model gateway in the place of a provider:
/// the provider whose API it speaks, what stands before the paths, and what each call says about
/// the run. The Go `wire.ModelGateway`.
public struct GatewayModelGateway: Sendable, Equatable {
    public var provider: String
    /// Empty, or a path without a slash at its end.
    public var base: String
    public var run: String
    /// What the run may cost, in the unit of the gateway. nil: no ceiling.
    public var ceiling: Int64?

    public init(provider: String, base: String, run: String, ceiling: Int64? = nil) {
        self.provider = provider
        self.base = base
        self.run = run
        self.ceiling = ceiling
    }
}

/// One network rule, the Go `wire.Rule`. aviaryd fills every default before it
/// sends a rule, so `maxRequestBytes` is always set.
public struct GatewayRule: Sendable, Equatable {
    /// The default of `maxRequestBytes` (`schemas/rule.schema.json`: 1 MiB).
    public static let defaultMaxRequestBytes: Int64 = 1024 * 1024

    public var id: String
    public var name: String?
    /// Only `http` in v1.
    public var networkProtocol: String
    public var host: String
    /// nil when the rule names no port.
    public var port: Int?
    public var methods: [String]
    public var paths: [String]
    public var credential: String?
    public var maxRequestBytes: Int64
    public var websocket: Bool
    public var schema: String?
    public var modelGateway: GatewayModelGateway?

    public init(
        id: String, name: String? = nil, networkProtocol: String = "http", host: String,
        port: Int? = nil, methods: [String] = [], paths: [String] = [],
        credential: String? = nil, maxRequestBytes: Int64 = GatewayRule.defaultMaxRequestBytes,
        websocket: Bool = false, schema: String? = nil
    ) {
        self.id = id
        self.name = name
        self.networkProtocol = networkProtocol
        self.host = host
        self.port = port
        self.methods = methods
        self.paths = paths
        self.credential = credential
        self.maxRequestBytes = maxRequestBytes
        self.websocket = websocket
        self.schema = schema
    }
}

/// What `av-proxy` and `av-injector` decide with, the Go `wire.Policy`.
public struct GatewayPolicy: Sendable, Equatable {
    public var rules: [GatewayRule]
    /// `run.network.deny` and the always-blocked hosts.
    public var deny: [String]
    /// `run.network.allowPrivate`, CIDR ranges.
    public var allowPrivate: [String]
    /// `run.network.tlsPassthrough`, the bypass list: host patterns whose TLS on
    /// port 443 is relayed unread.
    public var bypass: [String]

    public init(
        rules: [GatewayRule] = [], deny: [String] = [], allowPrivate: [String] = [],
        bypass: [String] = []
    ) {
        self.rules = rules
        self.deny = deny
        self.allowPrivate = allowPrivate
        self.bypass = bypass
    }
}

/// The Go `wire.Start`: the first control message of `av-netstack` and `av-proxy`, and the
/// second of `av-injector`.
public struct GatewayStart: Sendable, Equatable {
    public var mode: GatewayMode
    /// The host names and patterns the netstack answers for.
    public var names: [String]
    public var policy: GatewayPolicy
    /// The ids of the agent's own rules in `policy.rules`. Mode `blocked` lets
    /// only these match. Sent only when not empty.
    public var agentRuleIds: [String]
    /// The MCP rules and Mac loopback ports of mode `agent-mcp`. Empty in
    /// every other mode.
    public var mcp: GatewayMcp
    /// The Mac loopback port of av-registry, the container image cache, or 0 when
    /// the cache is off. The Go `wire.Start.RegistryPort`: sent only when not 0, in every mode.
    public var registryPort: Int
    /// The Go `wire.Start.Fold`: `off`, `rules` or `model`. Sent as `fold` only for `rules` and
    /// `model`; an absent field is `off`.
    public var fold: String
    /// The Go `wire.MostModelCalls`, the highest limit.
    static let mostModelCalls = 1_000_000
    /// The Go `wire.Start.MaxModelCalls`, `run.maxModelCalls`: sent only when a limit is set.
    public var maxModelCalls: Int?

    public init(
        mode: GatewayMode, names: [String] = [], policy: GatewayPolicy = GatewayPolicy(),
        agentRuleIds: [String] = [], mcp: GatewayMcp = GatewayMcp(), registryPort: Int = 0,
        fold: String = "off"
    ) {
        self.fold = fold
        self.mode = mode
        self.names = names
        self.policy = policy
        self.agentRuleIds = agentRuleIds
        self.mcp = mcp
        self.registryPort = registryPort
    }
}

/// What mode `agent-mcp` adds to the agent's own rules: the ids of the MCP
/// servers' rules in the policy, and the Mac loopback ports the VM may reach through the
/// gateway's forward. Both are sent only in mode `agent-mcp` and only when not empty.
public struct GatewayMcp: Sendable, Equatable {
    public var ruleIds: [String]
    public var loopbackPorts: [Int]

    public init(ruleIds: [String] = [], loopbackPorts: [Int] = []) {
        self.ruleIds = ruleIds
        self.loopbackPorts = loopbackPorts
    }

    var isEmpty: Bool { ruleIds.isEmpty && loopbackPorts.isEmpty }
}

/// The kinds of a credential.
public enum GatewayCredentialKind: String, Sendable, Equatable {
    /// The secret goes into a header, after a prefix.
    case header
    /// The secret is the password of HTTP basic auth.
    case basic
    /// A key in the authorization field: alone, after `Bearer` or `token`, or in basic auth.
    case authorization
}

/// One credential slot of a run, the Go `wire.Credential`. It never prints its secret.
public struct GatewayCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var slot: String
    public var kind: GatewayCredentialKind
    /// The header, lower case, for kind header.
    public var header: String
    /// The text before the secret in the header, such as `Bearer `.
    public var prefix: String
    /// What the VM holds instead of the secret.
    public var placeholder: String
    public var secret: Secret
    /// The only hosts the secret may go to. Empty: the one host of the rules that name the slot.
    public var hosts: [String] = []
    /// The hosts out of `hosts` for which the person is asked first.
    public var askHosts: [String] = []

    public init(
        slot: String, kind: GatewayCredentialKind = .header, header: String = "",
        prefix: String = "", placeholder: String, secret: Secret
    ) {
        self.slot = slot
        self.kind = kind
        self.header = header
        self.prefix = prefix
        self.placeholder = placeholder
        self.secret = secret
    }

    /// The prefix of a slot format `<prefix>{secret}`, or nil when the format is
    /// not of that form.
    public static func prefix(ofFormat format: String) -> String? {
        let marker = "{secret}"
        guard format.hasSuffix(marker) else { return nil }
        let prefix = String(format.dropLast(marker.count))
        return prefix.contains(marker) ? nil : prefix
    }

    public var description: String { "credential \(slot) (\(kind.rawValue)) \(Secret.redacted)" }
    public var debugDescription: String { description }
}

/// The Go `wire.InjectorConfig`: the first control message of `av-injector`.
public struct GatewayInjectorConfig: Sendable {
    public var credentials: [GatewayCredential]
    public var allowPrivate: [String]
    /// The number of firewall ranges the `block-ranges` frames after this one carry, 0 for none.
    /// av-injector refuses the start when another number arrives, so a lost frame fails the run.
    public var blockRanges: Int

    public init(
        credentials: [GatewayCredential] = [], allowPrivate: [String] = [], blockRanges: Int = 0
    ) {
        self.credentials = credentials
        self.allowPrivate = allowPrivate
        self.blockRanges = blockRanges
    }
}

/// Why a range is blocked. The raw values are also the words of a refusal's record reason: `firewall-address`, or `firewall-country: <code>`.
public enum GatewayBlockReason: String, Sendable, Equatable, Hashable, CaseIterable {
    /// A range of `run.network.blockAddresses`.
    case address = "firewall-address"
    /// A range of a country in `run.network.blockCountries`.
    case country = "firewall-country"

    /// The reason and the country code of a record's reason text, or nil when the text is not
    /// a firewall refusal.
    public static func parse(record text: String) -> (reason: GatewayBlockReason, country: String?)?
    {
        if text == GatewayBlockReason.address.rawValue { return (.address, nil) }
        let prefix = GatewayBlockReason.country.rawValue + ": "
        guard text.hasPrefix(prefix) else { return nil }
        let code = String(text.dropFirst(prefix.count))
        guard code.utf8.count == 2, code.utf8.allSatisfy({ (0x41...0x5A).contains($0) }) else {
            return nil
        }
        return (.country, code)
    }
}

/// One blocked range of addresses, both ends included, in the canonical text form (RFC 5952 for
/// IPv6; IPv4 never in its IPv4-mapped form).
public struct GatewayBlockRange: Sendable, Equatable, Hashable {
    public var from: String
    public var to: String
    public var reason: GatewayBlockReason
    /// The ISO 3166 code of a country range; nil for an address range.
    public var country: String?

    public init(from: String, to: String, reason: GatewayBlockReason, country: String? = nil) {
        self.from = from
        self.to = to
        self.reason = reason
        self.country = country
    }
}

/// One part of the run's firewall ranges, for av-injector, after `injector-config` and before
/// `start`. `part` counts from 1 to `parts`; `total` is the number of ranges in all parts.
public struct GatewayBlockRanges: Sendable, Equatable {
    public var part: Int
    public var parts: Int
    public var total: Int
    public var ranges: [GatewayBlockRange]

    public init(part: Int, parts: Int, total: Int, ranges: [GatewayBlockRange]) {
        self.part = part
        self.parts = parts
        self.total = total
        self.ranges = ranges
    }

    /// The parts of `ranges`, at most `maxBlockRangesPerFrame` each. No range gives no part.
    /// More than `maxBlockRanges` is refused with the name of the limit.
    public static func parts(
        _ ranges: [GatewayBlockRange]
    ) throws(GatewayWireError) -> [GatewayBlockRanges] {
        guard ranges.count <= GatewayWire.maxBlockRanges else {
            throw GatewayWireError(
                .invalid,
                "block ranges: \(ranges.count) ranges, more than the limit maxBlockRanges "
                    + "(\(GatewayWire.maxBlockRanges))")
        }
        let size = GatewayWire.maxBlockRangesPerFrame
        let count = (ranges.count + size - 1) / size
        return (0..<count).map { index in
            GatewayBlockRanges(
                part: index + 1, parts: count, total: ranges.count,
                ranges: Array(ranges[(index * size)..<min(ranges.count, (index + 1) * size)]))
        }
    }
}

/// A control message aviaryd sends.
public enum GatewayControl: Sendable {
    case start(GatewayStart)
    case injectorConfig(GatewayInjectorConfig)
    case allowRule(GatewayRule)
    /// Takes the rule with this id out of the live gateway.
    case removeRule(id: String)
    /// Answers a key question of av-injector.
    case keyAnswer(id: UInt64, answer: GatewayKeyAnswer)
    /// Switches the live network mode.
    /// `agentRules` are the agent's own rules for the new mode; the helpers replace the rules
    /// of the same ids at the same moment as the mode.
    /// `mcp` holds the MCP rule ids and loopback ports of mode `agent-mcp`; it
    /// is empty in every other mode, and the helpers then clear theirs.
    case setMode(mode: GatewayMode, agentRules: [GatewayRule], mcp: GatewayMcp = GatewayMcp())
    /// A new secret for a slot the run's `injector-config` named, for av-injector only: a linked sign-in's token was renewed.
    case setCredential(slot: String, secret: Secret)
    /// Binds a password fake of the agent browser to its real value, for av-injector only. `site` is the host the person typed on; the injector binds
    /// the fake to that host's registrable domain.
    case setBrowserSecret(GatewayBrowserSecret)
    /// Cookies of a scope for av-injector (Go `wire.BrowserCookies`).
    case browserCookies(GatewayBrowserCookies)
    /// Drops the cookies and password fakes of a scope, or of some sites of it, from
    /// av-injector (Go `wire.ClearBrowserScope`).
    case clearBrowserScope(GatewayBrowserClear)
    case stop(reason: String?)
    /// One part of the firewall ranges, for av-injector only.
    case blockRanges(GatewayBlockRanges)

    var typeName: String {
        switch self {
        case .start: return "start"
        case .injectorConfig: return "injector-config"
        case .allowRule: return "allow-rule"
        case .removeRule: return "remove-rule"
        case .keyAnswer: return "key-answer"
        case .setMode: return "set-mode"
        case .setCredential: return "set-credential"
        case .setBrowserSecret: return "set-browser-secret"
        case .browserCookies: return "browser-cookies"
        case .clearBrowserScope: return "clear-browser-scope"
        case .stop: return "stop"
        case .blockRanges: return "block-ranges"
        }
    }
}

/// The bytes of one frame. The storage is wiped when the last reference goes, since a frame
/// may hold a secret. It never prints its bytes.
public final class GatewayFrame: @unchecked Sendable, CustomStringConvertible {
    // Unchecked: the storage is written once in `init` and only read afterwards, except by
    // `wipe`, which its one sender calls after the last write.
    private let storage: UnsafeMutableBufferPointer<UInt8>

    init(storage: UnsafeMutableBufferPointer<UInt8>) {
        self.storage = storage
    }

    deinit {
        wipe()
        storage.deallocate()
    }

    /// Zeroes the bytes now, for a frame that holds a secret and was sent. The frame must not
    /// be sent again.
    func wipe() {
        if let base = storage.baseAddress {
            _ = memset_s(base, storage.count, 0, storage.count)
        }
    }

    /// The length prefix and the payload.
    public var count: Int { storage.count }

    /// Lends the bytes to `body`. The pointer must not escape.
    public func withBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(storage))
    }

    /// A copy of the bytes, for tests of frames that hold no secret.
    var bytes: [UInt8] { Array(storage) }

    public var description: String { "frame of \(storage.count) bytes" }
}

extension GatewayWire {
    /// Encodes a control message as one frame. Checks the limits of `limits.go` first; the
    /// helper checks the rest again.
    public static func frame(_ message: GatewayControl) throws(GatewayWireError) -> GatewayFrame {
        try ControlCheck.check(message)
        var counter = JSONSink(buffer: nil)
        emit(message, into: &counter)
        let payload = counter.count
        guard payload <= maxFrameBytes else { throw GatewayWireError(.frameTooLarge, "") }
        let storage = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: headerBytes + payload)
        storage.initialize(repeating: 0)
        storage[0] = UInt8(truncatingIfNeeded: payload >> 24)
        storage[1] = UInt8(truncatingIfNeeded: payload >> 16)
        storage[2] = UInt8(truncatingIfNeeded: payload >> 8)
        storage[3] = UInt8(truncatingIfNeeded: payload)
        var writer = JSONSink(
            buffer: UnsafeMutableBufferPointer(rebasing: storage[headerBytes...]))
        emit(message, into: &writer)
        return GatewayFrame(storage: storage)
    }

    /// Wraps a payload in a frame, as `AppendFrame` does. For payloads without a secret.
    public static func frame(payload: [UInt8]) throws(GatewayWireError) -> [UInt8] {
        guard !payload.isEmpty else { throw GatewayWireError(.emptyFrame, "") }
        guard payload.count <= maxFrameBytes else { throw GatewayWireError(.frameTooLarge, "") }
        let n = UInt32(payload.count)
        return [UInt8(n >> 24), UInt8((n >> 16) & 0xff), UInt8((n >> 8) & 0xff), UInt8(n & 0xff)]
            + payload
    }

    /// Splits the first frame off `bytes`: its payload and the bytes after it. Refuses an empty
    /// or oversized frame before it looks at the payload, and a frame cut short.
    public static func splitFrame(
        _ bytes: [UInt8]
    ) throws(GatewayWireError) -> (payload: [UInt8], rest: [UInt8]) {
        guard bytes.count >= headerBytes else { throw GatewayWireError(.truncated, "") }
        let size = try payloadSize(header: bytes[0..<headerBytes])
        guard bytes.count >= headerBytes + size else { throw GatewayWireError(.truncated, "") }
        return (
            Array(bytes[headerBytes..<(headerBytes + size)]),
            Array(bytes[(headerBytes + size)...])
        )
    }

    /// The payload length of a frame header, checked against the limits.
    static func payloadSize(header: ArraySlice<UInt8>) throws(GatewayWireError) -> Int {
        let start = header.startIndex
        let size =
            Int(header[start]) << 24 | Int(header[start + 1]) << 16 | Int(header[start + 2]) << 8
            | Int(header[start + 3])
        guard size > 0 else { throw GatewayWireError(.emptyFrame, "") }
        guard size <= maxFrameBytes else { throw GatewayWireError(.frameTooLarge, "") }
        return size
    }

    // MARK: Encoding

    private static func emit(_ message: GatewayControl, into sink: inout JSONSink) {
        sink.raw("{\"version\":\(version),\"type\":")
        sink.string(message.typeName)
        sink.raw(",\"body\":")
        switch message {
        case .start(let start):
            sink.raw("{\"mode\":")
            sink.string(start.mode.rawValue)
            sink.raw(",\"names\":")
            sink.strings(start.names)
            sink.raw(",\"policy\":{\"rules\":[")
            for (index, rule) in start.policy.rules.enumerated() {
                if index > 0 { sink.raw(",") }
                emit(rule, into: &sink)
            }
            sink.raw("],\"deny\":")
            sink.strings(start.policy.deny)
            sink.raw(",\"allowPrivate\":")
            sink.strings(start.policy.allowPrivate)
            sink.raw(",\"bypass\":")
            sink.strings(start.policy.bypass)
            sink.raw("}")
            // Optional on the wire, so a start without agent rules is unchanged.
            if !start.agentRuleIds.isEmpty {
                sink.raw(",\"agentRuleIds\":")
                sink.strings(start.agentRuleIds)
            }
            emit(start.mcp, into: &sink)
            // Optional on the wire, so a start without the cache is unchanged.
            if start.registryPort != 0 {
                sink.raw(",\"registryPort\":\(start.registryPort)")
            }
            // Optional on the wire; absent, empty and unknown mean off.
            if start.fold == "rules" || start.fold == "model" {
                sink.raw(",\"fold\":")
                sink.string(start.fold)
            }
            if let most = start.maxModelCalls { sink.raw(",\"maxModelCalls\":\(most)") }
            sink.raw("}")
        case .injectorConfig(let config):
            sink.raw("{\"credentials\":[")
            for (index, credential) in config.credentials.enumerated() {
                if index > 0 { sink.raw(",") }
                sink.raw("{\"slot\":")
                sink.string(credential.slot)
                sink.raw(",\"kind\":")
                sink.string(credential.kind.rawValue)
                if !credential.header.isEmpty {
                    sink.raw(",\"header\":")
                    sink.string(credential.header)
                }
                if !credential.prefix.isEmpty {
                    sink.raw(",\"prefix\":")
                    sink.string(credential.prefix)
                }
                sink.raw(",\"placeholder\":")
                sink.string(credential.placeholder)
                sink.raw(",\"secret\":")
                credential.secret.withBytes { sink.string(bytes: $0) }
                if !credential.hosts.isEmpty {
                    sink.raw(",\"hosts\":")
                    sink.strings(credential.hosts)
                }
                if !credential.askHosts.isEmpty {
                    sink.raw(",\"askHosts\":")
                    sink.strings(credential.askHosts)
                }
                sink.raw("}")
            }
            sink.raw("],\"allowPrivate\":")
            sink.strings(config.allowPrivate)
            sink.raw(",\"blockRanges\":\(config.blockRanges)}")
        case .allowRule(let rule):
            sink.raw("{\"rule\":")
            emit(rule, into: &sink)
            sink.raw("}")
        case .keyAnswer(let id, let answer):
            sink.raw("{\"id\":\(id),\"answer\":")
            sink.string(answer.rawValue)
            sink.raw("}")
        case .removeRule(let id):
            sink.raw("{\"id\":")
            sink.string(id)
            sink.raw("}")
        case .setMode(let mode, let agentRules, let mcp):
            sink.raw("{\"mode\":")
            sink.string(mode.rawValue)
            sink.raw(",\"agentRules\":[")
            for (index, rule) in agentRules.enumerated() {
                if index > 0 { sink.raw(",") }
                emit(rule, into: &sink)
            }
            sink.raw("]")
            emit(mcp, into: &sink)
            sink.raw("}")
        case .setCredential(let slot, let secret):
            // The secret is written straight into the frame's storage, as for
            // `injector-config`; the frame wipes it when it goes.
            sink.raw("{\"slot\":")
            sink.string(slot)
            sink.raw(",\"secret\":")
            secret.withBytes { sink.string(bytes: $0) }
            sink.raw("}")
        case .setBrowserSecret(let item):
            // As `set-credential`: the secret goes straight into the frame's storage.
            sink.raw("{\"scope\":")
            sink.string(item.scope)
            sink.raw(",\"site\":")
            sink.string(item.site)
            sink.raw(",\"fake\":")
            sink.string(item.fake)
            sink.raw(",\"secret\":")
            if item.drop {
                // A drop carries no value (Go `SetBrowserSecret.Drop`).
                sink.raw("\"\"")
            } else {
                item.secret.withBytes { sink.string(bytes: $0) }
            }
            if !item.field.isEmpty {
                sink.raw(",\"field\":")
                sink.string(item.field)
            }
            if item.drop { sink.raw(",\"drop\":true") }
            if item.basic {
                sink.raw(",\"user\":")
                sink.string(item.user)
                sink.raw(",\"basic\":true")
            }
            sink.raw("}")
        case .browserCookies(let frame):
            // The values go straight into the frame's storage; the frame wipes them.
            sink.raw("{\"scope\":")
            sink.string(frame.scope)
            sink.raw(frame.run ? ",\"run\":true,\"items\":[" : ",\"run\":false,\"items\":[")
            for (index, item) in frame.items.enumerated() {
                if index > 0 { sink.raw(",") }
                sink.raw("{\"site\":")
                sink.string(item.site)
                sink.raw(",\"host\":")
                sink.string(item.host)
                sink.raw(",\"name\":")
                sink.string(item.name)
                sink.raw(",\"placeholder\":")
                sink.string(item.placeholder)
                sink.raw(",\"value\":")
                if let value = item.value {
                    value.withBytes { sink.string(bytes: $0) }
                } else {
                    sink.raw("\"\"")
                }
                sink.raw(",\"attrs\":")
                sink.string(item.attrs)
                sink.raw("}")
            }
            sink.raw("]}")
        case .clearBrowserScope(let frame):
            sink.raw("{\"scope\":")
            sink.string(frame.scope)
            sink.raw(",\"sites\":[")
            for (index, site) in frame.sites.enumerated() {
                if index > 0 { sink.raw(",") }
                sink.string(site)
            }
            sink.raw("]}")
        case .stop(let reason):
            if let reason, !reason.isEmpty {
                sink.raw("{\"reason\":")
                sink.string(reason)
                sink.raw("}")
            } else {
                sink.raw("{}")
            }
        case .blockRanges(let block):
            sink.raw("{\"part\":\(block.part),\"parts\":\(block.parts),\"total\":\(block.total)")
            sink.raw(",\"ranges\":[")
            for (index, range) in block.ranges.enumerated() {
                if index > 0 { sink.raw(",") }
                sink.raw("{\"from\":")
                sink.string(range.from)
                sink.raw(",\"to\":")
                sink.string(range.to)
                sink.raw(",\"reason\":")
                sink.string(range.reason.rawValue)
                if let country = range.country, !country.isEmpty {
                    sink.raw(",\"country\":")
                    sink.string(country)
                }
                sink.raw("}")
            }
            sink.raw("]}")
        }
        sink.raw("}")
    }

    /// The fields in the order of the Go struct, with `omitempty` fields left out when empty.
    /// The MCP fields of `start` and `set-mode`. Optional on the wire, so a
    /// message without them is unchanged.
    private static func emit(_ mcp: GatewayMcp, into sink: inout JSONSink) {
        if !mcp.ruleIds.isEmpty {
            sink.raw(",\"mcpRuleIds\":")
            sink.strings(mcp.ruleIds)
        }
        if !mcp.loopbackPorts.isEmpty {
            sink.raw(",\"loopbackPorts\":[")
            sink.raw(mcp.loopbackPorts.map(String.init).joined(separator: ","))
            sink.raw("]")
        }
    }

    private static func emit(_ rule: GatewayRule, into sink: inout JSONSink) {
        sink.raw("{\"id\":")
        sink.string(rule.id)
        if let name = rule.name, !name.isEmpty {
            sink.raw(",\"name\":")
            sink.string(name)
        }
        sink.raw(",\"protocol\":")
        sink.string(rule.networkProtocol)
        sink.raw(",\"host\":")
        sink.string(rule.host)
        if let port = rule.port, port != 0 {
            sink.raw(",\"port\":\(port)")
        }
        if !rule.methods.isEmpty {
            sink.raw(",\"methods\":")
            sink.strings(rule.methods)
        }
        if !rule.paths.isEmpty {
            sink.raw(",\"paths\":")
            sink.strings(rule.paths)
        }
        if let credential = rule.credential, !credential.isEmpty {
            sink.raw(",\"credential\":")
            sink.string(credential)
        }
        sink.raw(",\"maxRequestBytes\":\(rule.maxRequestBytes)")
        if rule.websocket {
            sink.raw(",\"websocket\":true")
        }
        if let schema = rule.schema, !schema.isEmpty {
            sink.raw(",\"schema\":")
            sink.string(schema)
        }
        if let gateway = rule.modelGateway {
            sink.raw(",\"modelGateway\":{\"for\":")
            sink.string(gateway.provider)
            if !gateway.base.isEmpty {
                sink.raw(",\"base\":")
                sink.string(gateway.base)
            }
            sink.raw(",\"run\":")
            sink.string(gateway.run)
            if let ceiling = gateway.ceiling { sink.raw(",\"ceiling\":\(ceiling)") }
            sink.raw("}")
        }
        sink.raw("}")
    }
}

/// Writes JSON bytes into a fixed buffer, or only counts them when there is none. The frame is
/// made in two passes, so the buffer never grows and no partial copy of a secret is left in
/// freed memory.
private struct JSONSink {
    var buffer: UnsafeMutableBufferPointer<UInt8>?
    var count = 0

    mutating func byte(_ value: UInt8) {
        if let buffer { buffer[count] = value }
        count += 1
    }

    mutating func raw(_ text: String) {
        for value in text.utf8 { byte(value) }
    }

    mutating func string(_ text: String) {
        byte(0x22)
        for value in text.utf8 { escaped(value) }
        byte(0x22)
    }

    mutating func string(bytes: UnsafeRawBufferPointer) {
        byte(0x22)
        for value in bytes { escaped(value) }
        byte(0x22)
    }

    mutating func strings(_ list: [String]) {
        byte(0x5B)
        for (index, text) in list.enumerated() {
            if index > 0 { byte(0x2C) }
            string(text)
        }
        byte(0x5D)
    }

    private static let hex = Array("0123456789abcdef".utf8)

    private mutating func escaped(_ value: UInt8) {
        switch value {
        case 0x22, 0x5C:
            byte(0x5C)
            byte(value)
        // Go's `json.Marshal` also escapes <, > and &, so the bytes match the Go encoder's.
        case 0..<0x20, 0x3C, 0x3E, 0x26:
            for part in Array("\\u00".utf8) { byte(part) }
            byte(Self.hex[Int(value >> 4)])
            byte(Self.hex[Int(value & 0x0f)])
        default:
            byte(value)
        }
    }
}

/// The checks aviaryd makes before it sends a control message: the same limits and forms as
/// the Go `Validate`, except the ranges `allowPrivate` may open, which the helpers check
/// (`netcheck.ValidateAllowPrivate`).
enum ControlCheck {
    static func check(_ message: GatewayControl) throws(GatewayWireError) {
        switch message {
        case .start(let start):
            try list("names", start.names.count, GatewayWire.maxNames)
            for (index, name) in start.names.enumerated() {
                try hostPattern("names[\(index)]", name)
            }
            try policy(start.policy)
            // As the Go `checkAgentRuleIDs`: each id is valid, once, and names a
            // rule of the policy.
            try list("agentRuleIds", start.agentRuleIds.count, GatewayWire.maxRules)
            let held = Set(start.policy.rules.map(\.id))
            var seenIds = Set<String>()
            for (index, id) in start.agentRuleIds.enumerated() {
                let field = "agentRuleIds[\(index)]"
                guard held.contains(id) else { throw invalid(field, "names no rule of the policy") }
                guard seenIds.insert(id).inserted else { throw invalid(field, "duplicate rule id") }
            }
            try mcp(start.mode, start.mcp, held: held)
            // The Go `Start.Validate`: 0, or a loopback port of 1024 or above.
            if start.registryPort != 0 {
                guard (GatewayWire.minLoopbackPort...65535).contains(start.registryPort) else {
                    throw invalid("registryPort", "not a loopback port of 1024 or above")
                }
            }
        case .injectorConfig(let config):
            try list("credentials", config.credentials.count, GatewayWire.maxCredentials)
            var slots = Set<String>()
            var placeholders = Set<String>()
            for (index, credential) in config.credentials.enumerated() {
                let field = "credentials[\(index)]"
                try self.credential(field, credential)
                guard slots.insert(credential.slot).inserted else {
                    throw invalid("\(field).slot", "duplicate slot")
                }
                guard placeholders.insert(credential.placeholder).inserted else {
                    throw invalid("\(field).placeholder", "duplicate placeholder")
                }
            }
            guard (0...GatewayWire.maxBlockRanges).contains(config.blockRanges) else {
                throw invalid(
                    "blockRanges",
                    "not from 0 to \(GatewayWire.maxBlockRanges) (the limit maxBlockRanges)")
            }
            try ranges("allowPrivate", config.allowPrivate)
        case .allowRule(let rule):
            try self.rule("rule", rule)
        case .keyAnswer(let id, _):
            guard id != 0 else { throw Check.invalid("id", "zero") }
        case .removeRule(let id):
            try Check.identifier("id", id, required: true)
        case .setMode(let mode, let agentRules, let mcp):
            try list("agentRules", agentRules.count, GatewayWire.maxRules)
            var seen = Set<String>()
            for (index, rule) in agentRules.enumerated() {
                try self.rule("agentRules[\(index)]", rule)
                guard seen.insert(rule.id).inserted else {
                    throw invalid("agentRules[\(index)].id", "duplicate rule id")
                }
            }
            // The helpers check that each MCP id names a rule they hold.
            try self.mcp(mode, mcp, held: nil)
        case .setCredential(let slot, let secret):
            // The same limits as a credential of `injector-config`. `Secret` already holds
            // 1 to 16 KiB of printable ASCII.
            try Check.identifier("slot", slot, required: true)
            guard secret.count <= GatewayWire.maxCredentialBytes else {
                throw invalid("secret", "longer than 16384 bytes")
            }
        case .setBrowserSecret(let item):
            try GatewayBrowserSecret.check(item)
        case .browserCookies(let frame):
            try GatewayBrowserCookies.check(frame)
        case .clearBrowserScope(let frame):
            try GatewayBrowserClear.check(frame)
        case .stop(let reason):
            try Check.text("reason", reason ?? "", GatewayWire.maxReasonBytes, required: false)
        case .blockRanges(let block):
            try blockRanges(block)
        }
    }

    /// The Go `checkMcpFields` and `checkRuleIDs`: the fields only in mode
    /// `agent-mcp`; each id valid, once, and in `held` when that is known; each port from 1 to
    /// 65535, once, at most `maxLoopbackPorts`.
    static func mcp(_ mode: GatewayMode, _ mcp: GatewayMcp, held: Set<String>?)
        throws(GatewayWireError)
    {
        guard mode == .agentMcp || mcp.isEmpty else {
            throw invalid("mcpRuleIds", "only in mode agent-mcp")
        }
        try list("mcpRuleIds", mcp.ruleIds.count, GatewayWire.maxRules)
        var ids = Set<String>()
        for (index, id) in mcp.ruleIds.enumerated() {
            let field = "mcpRuleIds[\(index)]"
            try Check.identifier(field, id, required: true)
            if let held, !held.contains(id) { throw invalid(field, "names no rule of the policy") }
            guard ids.insert(id).inserted else { throw invalid(field, "duplicate rule id") }
        }
        try list("loopbackPorts", mcp.loopbackPorts.count, GatewayWire.maxLoopbackPorts)
        var ports = Set<Int>()
        for (index, port) in mcp.loopbackPorts.enumerated() {
            let field = "loopbackPorts[\(index)]"
            guard (1...65535).contains(port) else { throw invalid(field, "not from 1 to 65535") }
            // The gateway cannot check that a port belongs to an
            // MCP server, so the system ports, which hold the Mac's own services, are refused.
            guard port >= GatewayWire.minLoopbackPort else {
                throw invalid(field, "a system port below \(GatewayWire.minLoopbackPort)")
            }
            guard ports.insert(port).inserted else { throw invalid(field, "duplicate port") }
        }
    }

    /// The form checks of `wire.BlockRanges.Validate`: counts, canonical ends of one family,
    /// sorted and not overlapping. av-injector checks them again, and the order across parts.
    private static func blockRanges(_ block: GatewayBlockRanges) throws(GatewayWireError) {
        guard (1...GatewayWire.maxBlockParts).contains(block.parts) else {
            throw invalid("parts", "not from 1 to \(GatewayWire.maxBlockParts)")
        }
        guard (1...block.parts).contains(block.part) else {
            throw invalid("part", "not from 1 to parts")
        }
        guard (1...GatewayWire.maxBlockRanges).contains(block.total) else {
            throw invalid(
                "total", "not from 1 to \(GatewayWire.maxBlockRanges) (the limit maxBlockRanges)")
        }
        guard !block.ranges.isEmpty else { throw invalid("ranges", "empty") }
        try list("ranges", block.ranges.count, GatewayWire.maxBlockRangesPerFrame)
        var last: FirewallAddress?
        for (index, range) in block.ranges.enumerated() {
            let field = "ranges[\(index)]"
            guard let from = FirewallAddress(canonical: range.from) else {
                throw invalid("\(field).from", "not an address in canonical form")
            }
            guard let to = FirewallAddress(canonical: range.to) else {
                throw invalid("\(field).to", "not an address in canonical form")
            }
            guard from.isV4 == to.isV4 else { throw invalid(field, "ends of two families") }
            guard from.value <= to.value else { throw invalid(field, "from is above to") }
            switch range.reason {
            case .address:
                guard range.country == nil || range.country == "" else {
                    throw invalid("\(field).country", "set for an address range")
                }
            case .country:
                guard let code = range.country, code.utf8.count == 2,
                    code.utf8.allSatisfy({ (0x41...0x5A).contains($0) })
                else { throw invalid("\(field).country", "not two capital letters") }
            }
            if let last, !last.isBelow(from) {
                throw invalid(field, "not above the range before it")
            }
            last = to
        }
    }

    private static func policy(_ policy: GatewayPolicy) throws(GatewayWireError) {
        try list("policy.rules", policy.rules.count, GatewayWire.maxRules)
        var seen = Set<String>()
        for (index, rule) in policy.rules.enumerated() {
            try self.rule("policy.rules[\(index)]", rule)
            guard seen.insert(rule.id).inserted else {
                throw invalid("policy.rules[\(index)].id", "duplicate rule id")
            }
        }
        try list("policy.deny", policy.deny.count, GatewayWire.maxDenyEntries)
        for (index, host) in policy.deny.enumerated() {
            try hostPattern("policy.deny[\(index)]", host)
        }
        try ranges("policy.allowPrivate", policy.allowPrivate)
        try list("policy.bypass", policy.bypass.count, GatewayWire.maxBypassEntries)
        for (index, host) in policy.bypass.enumerated() {
            try hostPattern("policy.bypass[\(index)]", host)
        }
    }

    private static func rule(_ field: String, _ rule: GatewayRule) throws(GatewayWireError) {
        try Check.identifier("\(field).id", rule.id, required: true)
        // The ids of the Mac loopback forward are reserved, as in
        // the Go `policy.LoopbackRulePrefix`.
        guard !rule.id.hasPrefix(GatewayWire.loopbackRulePrefix) else {
            throw invalid("\(field).id", "the prefix \(GatewayWire.loopbackRulePrefix) is reserved")
        }
        try Check.text(
            "\(field).name", rule.name ?? "", GatewayWire.maxRuleNameBytes, required: false)
        guard rule.networkProtocol == "http" else {
            throw invalid("\(field).protocol", "not one of http")
        }
        try hostPattern("\(field).host", rule.host)
        if let port = rule.port, port != 0, !(1...65535).contains(port) {
            throw invalid("\(field).port", "not a port from 1 to 65535")
        }
        try list("\(field).methods", rule.methods.count, GatewayWire.maxMethods)
        for (index, method) in rule.methods.enumerated() {
            try Check.method("\(field).methods[\(index)]", method)
        }
        try list("\(field).paths", rule.paths.count, GatewayWire.maxPaths)
        for (index, path) in rule.paths.enumerated() {
            guard path.utf8.count <= GatewayWire.maxPathBytes, Check.isPathPattern(path) else {
                throw invalid("\(field).paths[\(index)]", "not in the allowed form")
            }
        }
        try Check.identifier("\(field).credential", rule.credential ?? "", required: false)
        guard rule.maxRequestBytes >= 0, rule.maxRequestBytes <= GatewayWire.maxSafeInteger else {
            throw invalid("\(field).maxRequestBytes", "not from 0 to 2^53 - 1")
        }
        try Check.identifier("\(field).schema", rule.schema ?? "", required: false)
        if let gateway = rule.modelGateway {
            guard !rule.host.contains("*"), !(rule.schema ?? "").isEmpty, !rule.paths.isEmpty,
                rule.paths.allSatisfy({ $0.hasPrefix(gateway.base + "/") }), !gateway.run.isEmpty,
                gateway.ceiling ?? 1 > 0
            else { throw invalid("\(field).modelGateway", "not in the allowed form") }
        }
    }

    private static func credential(
        _ field: String, _ credential: GatewayCredential
    ) throws(GatewayWireError) {
        try Check.identifier("\(field).slot", credential.slot, required: true)
        switch credential.kind {
        case .header:
            guard !credential.header.isEmpty,
                credential.header.utf8.count <= GatewayWire.maxHeaderNameBytes,
                credential.header.utf8.allSatisfy(Check.isHeaderNameByte)
            else {
                throw invalid("\(field).header", "not in the allowed form")
            }
            guard credential.prefix.utf8.count <= GatewayWire.maxPrefixBytes,
                credential.prefix.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E })
            else {
                throw invalid("\(field).prefix", "longer than 32 bytes or not printable ASCII")
            }
        case .basic, .authorization:
            guard credential.header.isEmpty, credential.prefix.isEmpty else {
                throw invalid(
                    field, "\(credential.kind.rawValue) credential with a header or prefix")
            }
        }
        guard credential.kind != .authorization || !credential.hosts.isEmpty else {
            throw invalid("\(field).hosts", "an authorization credential without a host")
        }
        guard Set(credential.askHosts).isSubset(of: credential.hosts) else {
            throw invalid("\(field).askHosts", "not one of the hosts")
        }
        try list("\(field).askHosts", credential.askHosts.count, GatewayWire.maxCredentialHosts)
        try list("\(field).hosts", credential.hosts.count, GatewayWire.maxCredentialHosts)
        for (index, host) in credential.hosts.enumerated() {
            guard CredentialStore.isValid(host: host) else {
                throw invalid("\(field).hosts[\(index)]", "not a host name")
            }
        }
        try Check.text(
            "\(field).placeholder", credential.placeholder, GatewayWire.maxPlaceholderBytes,
            required: true)
        guard credential.placeholder.utf8.count >= GatewayWire.minPlaceholderBytes,
            !credential.placeholder.utf8.contains(where: { $0 == 0x20 || $0 == 0x3A })
        else {
            throw invalid(
                "\(field).placeholder", "shorter than 16 bytes, or holds a space or colon")
        }
        // `Secret` already holds 1 to 16 KiB of printable ASCII.
        guard credential.secret.count <= GatewayWire.maxCredentialBytes else {
            throw invalid("\(field).secret", "longer than 16384 bytes")
        }
        let same = credential.secret.withBytes { secret in
            Array(credential.placeholder.utf8).withUnsafeBytes {
                Secret.constantTimeEquals(secret, $0)
            }
        }
        guard !same else { throw invalid("\(field).secret", "equals the placeholder") }
    }

    private static func ranges(_ field: String, _ ranges: [String]) throws(GatewayWireError) {
        try list(field, ranges.count, GatewayWire.maxRanges)
        for (index, range) in ranges.enumerated() {
            guard range.utf8.count <= GatewayWire.maxCIDRBytes, Check.isMaskedCIDR(range) else {
                throw invalid("\(field)[\(index)]", "not a CIDR range with zero host bits")
            }
        }
    }

    private static func hostPattern(_ field: String, _ host: String) throws(GatewayWireError) {
        guard Check.isHostPattern(host) else { throw invalid(field, "not in the allowed form") }
    }

    private static func list(_ field: String, _ count: Int, _ max: Int) throws(GatewayWireError) {
        guard count <= max else { throw invalid(field, "more than \(max) entries") }
    }

    private static func invalid(_ field: String, _ rule: String) -> GatewayWireError {
        GatewayWireError(.invalid, "\(field): \(rule)")
    }
}

// MARK: Records

/// One row of the connections table, as a helper reports it.
public struct GatewayConnection: Sendable, Equatable {
    public var id: UInt64
    public var startTs: Int64
    public var endTs: Int64
    public var networkProtocol: String
    public var visibility: String
    public var name: String
    public var address: String
    public var port: Int
    public var sni: String
    public var alpn: String
    public var bytesUp: UInt64
    public var bytesDown: UInt64
    public var packetsUp: UInt64
    public var packetsDown: UInt64
    public var status: String
    public var ruleId: String
    public var reason: String
}

/// One HTTP exchange. `status` 0 means no response.
public struct GatewayExchange: Sendable, Equatable {
    public var id: UInt64
    public var connectionId: UInt64
    public var ts: Int64
    public var method: String
    public var host: String
    public var path: String
    public var status: Int
    public var bytesUp: UInt64
    public var bytesDown: UInt64
    public var durationMs: UInt64
    public var ruleId: String
    public var decision: String
    public var reason: String
    /// The proxy's own key of this exchange's `capture` records; 0 when nothing was captured.
    public var captureKey: UInt64 = 0
}

/// An attrs value of an event: a string or a whole number from 0 to 2^63-1 (trace contract 5).
public enum GatewayAttr: Sendable, Equatable {
    case string(String)
    case int(Int64)
}

/// One step of the model conversation, read by `av-proxy` from the traffic of a model API. The daemon adds the run, the source and the trust.
public struct GatewayEvent: Sendable, Equatable {
    public var ts: Int64
    public var kind: String
    public var origin: String
    public var status: String
    public var toolUseId: String
    public var summary: String
    public var attrs: [String: GatewayAttr]
    public var text: String
    public var textCut: Bool
    /// The share of each MCP server in the request's tool definitions, only on a `context`
    /// event; empty when the record has none.
    public var mcpServers: [MCPServerUse] = []
}

/// One chunk of a captured part of an HTTP exchange. The bytes are inert: the
/// daemon joins, hashes and stores them and never parses them.
public struct GatewayCapture: Sendable, Equatable {
    public var exchange: UInt64
    public var part: String
    /// From 0, at most 2^53 - 1 (no other bound).
    public var seq: Int
    public var data: [UInt8]
    public var last: Bool
    /// The sender did not send every byte of the part (a fault in the proxy's tee).
    public var cut: Bool
    /// The size of the whole part; on the last chunk only.
    public var size: UInt64 = 0
    /// The SHA-384 of the whole part in lowercase hex; on the last chunk only.
    public var sha384: String = ""
}

/// One drop counter, the total since the run started.
public struct GatewayDropCounter: Sendable, Equatable {
    public var kind: String
    public var packets: UInt64
    public var firstTs: Int64
    public var lastTs: Int64
}

/// A blocked misuse of a credential. It never carries the credential.
public struct GatewayAlert: Sendable, Equatable {
    public var ts: Int64
    public var kind: String
    public var host: String
    public var slot: String
    public var connectionId: UInt64
    public var exchangeId: UInt64
    public var detail: String
}

/// The Go `wire.SSHStream`: the host the VM talks SSH to while the stream is
/// open. `id` is the connection id of the stream.
public struct GatewaySSHStream: Sendable, Equatable {
    public var id: UInt64
    public var name: String
    public var open: Bool

    public init(id: UInt64, name: String, open: Bool) {
        self.id = id
        self.name = name
        self.open = open
    }
}

/// The Go `wire.SSHSession`: the server's host key and its signature over the
/// exchange hash of the first key exchange of an announced SSH stream.
public struct GatewaySSHSession: Sendable, Equatable {
    public static let maxHostKeyBytes = 8 * 1024
    public static let maxSignatureBytes = 4 * 1024

    public var id: UInt64
    public var name: String
    public var hostKey: [UInt8]
    public var signature: [UInt8]

    public init(id: UInt64, name: String, hostKey: [UInt8], signature: [UInt8]) {
        self.id = id
        self.name = name
        self.hostKey = hostKey
        self.signature = signature
    }
}

/// What a record says.
public enum GatewayRecordMessage: Sendable, Equatable {
    case connection(GatewayConnection)
    /// An SSH stream of `av-proxy` opened or ended.
    case sshStream(GatewaySSHStream)
    /// The key exchange proof of an open SSH stream of `av-proxy`.
    case sshSession(GatewaySSHSession)
    /// `av-proxy` refused a call to a model, because the run had made this many.
    case modelCallLimit(Int)
    /// The model gateway refused a call because of a ceiling of cost: whose, or empty.
    case modelGatewayCeiling(String)
    case exchange(GatewayExchange)
    case dropCounters([GatewayDropCounter])
    case alert(GatewayAlert)
    case keyQuestion(GatewayKeyQuestion)
    case keyUse(GatewayKeyUse)
    case event(GatewayEvent)
    case capture(GatewayCapture)
    /// The run CA certificate, in canonical PEM.
    case caCertificate(String)
    /// A cookie a site set, with its real value. It goes only to the
    /// encrypted store of its scope, never to `RecordSink`, a log or the trace.
    case browserCookieSeen(GatewayBrowserCookieSeen)

    /// The wire type name.
    public var typeName: String {
        switch self {
        case .connection: return "connection"
        case .sshStream: return "ssh-stream"
        case .sshSession: return "ssh-session"
        case .modelCallLimit: return "model-call-limit"
        case .modelGatewayCeiling: return "model-gateway-ceiling"
        case .exchange: return "exchange"
        case .dropCounters: return "drop-counters"
        case .alert: return "alert"
        case .keyQuestion: return "key-question"
        case .keyUse: return "key-use"
        case .event: return "event"
        case .capture: return "capture"
        case .caCertificate: return "ca-certificate"
        case .browserCookieSeen: return "browser-cookie-seen"
        }
    }
}

/// A decoded record and the helper that sent it. Each helper numbers its own connections, so
/// the sender is part of a connection's identity.
public struct GatewayRecord: Sendable, Equatable {
    public let helper: GatewayHelper
    public let message: GatewayRecordMessage

    public init(helper: GatewayHelper, message: GatewayRecordMessage) {
        self.helper = helper
        self.message = message
    }
}

extension GatewayWire {
    private static let controlTypes: Set<String> = [
        "start", "injector-config", "allow-rule", "remove-rule", "set-mode", "stop",
    ]
    private static let recordTypes: Set<String> = [
        "connection", "exchange", "drop-counters", "alert", "ca-certificate", "event", "capture",
        "browser-cookie-seen", "ssh-stream", "ssh-session", "key-question", "key-use",
        "model-call-limit", "model-gateway-ceiling",
    ]

    /// Decodes one record payload read on a record channel. Refuses everything the Go decoder
    /// refuses, at the first bad field.
    public static func decodeRecord(
        _ payload: [UInt8]
    ) throws(GatewayWireError) -> GatewayRecordMessage {
        guard !payload.isEmpty else { throw GatewayWireError(.emptyFrame, "") }
        guard payload.count <= maxFrameBytes else { throw GatewayWireError(.frameTooLarge, "") }
        guard isValidUTF8(payload) else { throw GatewayWireError(.schema, "$: invalid UTF-8") }

        var reader = StrictJSON(payload)
        var versionValue: Int64?
        var typeValue: String?
        var body: Range<Int>?
        try reader.openObject("$")
        var first = true
        var seen = Set<String>()
        while let key = try reader.nextKey("$", first: &first, seen: &seen) {
            switch key {
            case "version": versionValue = try reader.int("$.version")
            case "type": typeValue = try reader.string("$.type")
            case "body": body = try reader.skipValue("$.body")
            default: throw GatewayWireError(.schema, "$: unknown field")
            }
        }
        try reader.end()
        guard versionValue != nil else {
            throw GatewayWireError(.schema, "$: missing field version")
        }
        guard let typeValue else { throw GatewayWireError(.schema, "$: missing field type") }
        guard let body else { throw GatewayWireError(.schema, "$: missing field body") }
        guard versionValue == Int64(version) else {
            throw GatewayWireError(.invalid, "version: not \(version)")
        }
        if controlTypes.contains(typeValue) { throw GatewayWireError(.wrongChannel, "") }
        guard recordTypes.contains(typeValue) else { throw GatewayWireError(.unknownType, "") }

        var bodyReader = StrictJSON(payload, range: body, depth: 1)
        let message: GatewayRecordMessage
        switch typeValue {
        case "connection": message = .connection(try RecordDecode.connection(&bodyReader))
        case "ssh-stream": message = .sshStream(try RecordDecode.sshStream(&bodyReader))
        case "ssh-session": message = .sshSession(try RecordDecode.sshSession(&bodyReader))
        case "model-call-limit":
            message = .modelCallLimit(try RecordDecode.modelCallLimit(&bodyReader))
        case "model-gateway-ceiling":
            message = .modelGatewayCeiling(try RecordDecode.modelGatewayCeiling(&bodyReader))
        case "exchange": message = .exchange(try RecordDecode.exchange(&bodyReader))
        case "drop-counters": message = .dropCounters(try RecordDecode.dropCounters(&bodyReader))
        case "alert": message = .alert(try RecordDecode.alert(&bodyReader))
        case "key-question":
            message = .keyQuestion(try RecordDecode.keyQuestion(&bodyReader))
        case "key-use": message = .keyUse(try RecordDecode.keyUse(&bodyReader))
        case "event": message = .event(try RecordDecode.event(&bodyReader))
        case "capture": message = .capture(try RecordDecode.capture(&bodyReader))
        case "browser-cookie-seen":
            message = .browserCookieSeen(try GatewayBrowserCookieSeen.decode(&bodyReader))
        default: message = .caCertificate(try RecordDecode.caCertificate(&bodyReader))
        }
        try bodyReader.end()
        return message
    }

    /// Checks that a CA certificate from `av-proxy` names this run ("Aviary Run <run-id>"). The decoder has already checked its form.
    public static func checkCommonName(
        ofCertificate pem: String, runID: String
    ) throws(GatewayWireError) {
        guard let certificate = RecordDecode.certificate(pem),
            let name = commonName(certificate), name == caCommonNamePrefix + runID
        else {
            throw GatewayWireError(.invalid, "certificate: common name does not name this run")
        }
    }

    private static func commonName(_ certificate: SecCertificate) -> String? {
        var name: CFString?
        guard SecCertificateCopyCommonName(certificate, &name) == errSecSuccess else { return nil }
        return name as String?
    }

    static func isValidUTF8(_ bytes: [UInt8]) -> Bool {
        var iterator = bytes.makeIterator()
        var decoder = UTF8()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
    }
}

/// The typed decoders of the record bodies, with the checks of `record.go`.
enum RecordDecode {
    static let connectionProtocols: Set<String> = ["http", "https", "ssh", "dns", "tcp", "udp"]
    static let visibilities: Set<String> = ["inspected", "metadata-only", "blocked", "dropped"]
    static let statuses: Set<String> = ["completed", "reset", "refused", "blocked", "timed-out"]
    static let alertKinds: Set<String> = ["placeholder-misuse", "foreign-credential"]

    static func connection(_ r: inout StrictJSON) throws(GatewayWireError) -> GatewayConnection {
        var c = GatewayConnection(
            id: 0, startTs: 0, endTs: 0, networkProtocol: "", visibility: "", name: "",
            address: "", port: 0, sni: "", alpn: "", bytesUp: 0, bytesDown: 0, packetsUp: 0,
            packetsDown: 0, status: "", ruleId: "", reason: "")
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "id": c.id = try r.uint(path)
            case "startTs": c.startTs = try r.int(path)
            case "endTs": c.endTs = try r.int(path)
            case "protocol": c.networkProtocol = try r.string(path)
            case "visibility": c.visibility = try r.string(path)
            case "name": c.name = try r.string(path)
            case "address": c.address = try r.string(path)
            case "port": c.port = Int(try r.int(path))
            case "sni": c.sni = try r.string(path)
            case "alpn": c.alpn = try r.string(path)
            case "bytesUp": c.bytesUp = try r.uint(path)
            case "bytesDown": c.bytesDown = try r.uint(path)
            case "packetsUp": c.packetsUp = try r.uint(path)
            case "packetsDown": c.packetsDown = try r.uint(path)
            case "status": c.status = try r.string(path)
            case "ruleId": c.ruleId = try r.string(path)
            case "reason": c.reason = try r.string(path)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        try required(
            seen,
            [
                "id", "startTs", "protocol", "visibility", "bytesUp", "bytesDown", "packetsUp",
                "packetsDown", "status",
            ])
        guard c.id != 0 else { throw invalid("id", "zero") }
        try Check.count("id", c.id)
        try Check.time("startTs", c.startTs, required: true)
        try Check.time("endTs", c.endTs, required: false)
        if c.endTs != 0 && c.endTs < c.startTs { throw invalid("endTs", "before startTs") }
        try oneOf("protocol", c.networkProtocol, connectionProtocols)
        try oneOf("visibility", c.visibility, visibilities)
        try Check.host("name", c.name, required: false)
        try Check.address("address", c.address)
        try Check.port("port", c.port)
        try Check.host("sni", c.sni, required: false)
        try Check.text("alpn", c.alpn, GatewayWire.maxALPNBytes, required: false)
        for (field, value) in [
            ("bytesUp", c.bytesUp), ("bytesDown", c.bytesDown), ("packetsUp", c.packetsUp),
            ("packetsDown", c.packetsDown),
        ] {
            try Check.count(field, value)
        }
        try oneOf("status", c.status, statuses)
        try Check.identifier("ruleId", c.ruleId, required: false)
        try Check.text("reason", c.reason, GatewayWire.maxReasonBytes, required: false)
        return c
    }

    static func sshStream(_ r: inout StrictJSON) throws(GatewayWireError) -> GatewaySSHStream {
        var stream = GatewaySSHStream(id: 0, name: "", open: false)
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "id": stream.id = try r.uint(path)
            case "name": stream.name = try r.string(path)
            case "open": stream.open = try r.bool(path)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        for name in ["id", "name", "open"] where !seen.contains(name) {
            throw GatewayWireError(.schema, "$.body: missing field \(name)")
        }
        guard stream.id != 0 else { throw Check.invalid("id", "zero") }
        try Check.count("id", stream.id)
        try Check.host("name", stream.name, required: true)
        var v4 = in_addr()
        var v6 = in6_addr()
        guard inet_pton(AF_INET, stream.name, &v4) != 1,
            inet_pton(AF_INET6, stream.name, &v6) != 1
        else { throw Check.invalid("name", "an address is not a host name") }
        return stream
    }

    static func sshSession(
        _ r: inout StrictJSON
    ) throws(GatewayWireError) -> GatewaySSHSession {
        var session = GatewaySSHSession(id: 0, name: "", hostKey: [], signature: [])
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "id": session.id = try r.uint(path)
            case "name": session.name = try r.string(path)
            case "hostKey":
                session.hostKey = try r.base64(
                    path, maxDecoded: GatewaySSHSession.maxHostKeyBytes)
            case "signature":
                session.signature = try r.base64(
                    path, maxDecoded: GatewaySSHSession.maxSignatureBytes)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        for name in ["id", "name", "hostKey", "signature"] where !seen.contains(name) {
            throw GatewayWireError(.schema, "$.body: missing field \(name)")
        }
        guard session.id != 0 else { throw Check.invalid("id", "zero") }
        try Check.count("id", session.id)
        try Check.host("name", session.name, required: true)
        var v4 = in_addr()
        var v6 = in6_addr()
        guard inet_pton(AF_INET, session.name, &v4) != 1,
            inet_pton(AF_INET6, session.name, &v6) != 1
        else { throw Check.invalid("name", "an address is not a host name") }
        guard !session.hostKey.isEmpty else { throw Check.invalid("hostKey", "empty") }
        guard !session.signature.isEmpty else { throw Check.invalid("signature", "empty") }
        return session
    }

    static func exchange(_ r: inout StrictJSON) throws(GatewayWireError) -> GatewayExchange {
        var e = GatewayExchange(
            id: 0, connectionId: 0, ts: 0, method: "", host: "", path: "", status: 0, bytesUp: 0,
            bytesDown: 0, durationMs: 0, ruleId: "", decision: "", reason: "")
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "id": e.id = try r.uint(path)
            case "connectionId": e.connectionId = try r.uint(path)
            case "ts": e.ts = try r.int(path)
            case "method": e.method = try r.string(path)
            case "host": e.host = try r.string(path)
            case "path": e.path = try r.string(path)
            case "status": e.status = Int(try r.int(path))
            case "bytesUp": e.bytesUp = try r.uint(path)
            case "bytesDown": e.bytesDown = try r.uint(path)
            case "durationMs": e.durationMs = try r.uint(path)
            case "ruleId": e.ruleId = try r.string(path)
            case "decision": e.decision = try r.string(path)
            case "reason": e.reason = try r.string(path)
            case "captureKey": e.captureKey = try r.uint(path)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        try required(
            seen,
            [
                "id", "connectionId", "ts", "method", "host", "path", "bytesUp", "bytesDown",
                "decision",
            ]
        )
        guard e.id != 0 else { throw invalid("id", "zero") }
        guard e.connectionId != 0 else { throw invalid("connectionId", "zero") }
        for (field, value) in [
            ("id", e.id), ("connectionId", e.connectionId), ("bytesUp", e.bytesUp),
            ("bytesDown", e.bytesDown), ("durationMs", e.durationMs),
            ("captureKey", e.captureKey),
        ] {
            try Check.count(field, value)
        }
        try Check.time("ts", e.ts, required: true)
        try Check.method("method", e.method)
        try Check.host("host", e.host, required: true)
        try Check.requestPath("path", e.path)
        if e.status != 0 && !(100...599).contains(e.status) {
            throw invalid("status", "not an HTTP status from 100 to 599")
        }
        try Check.identifier("ruleId", e.ruleId, required: false)
        try oneOf("decision", e.decision, ["allowed", "blocked"])
        if e.decision == "blocked" && e.reason.isEmpty {
            throw invalid("reason", "empty for a blocked exchange")
        }
        try Check.text("reason", e.reason, GatewayWire.maxReasonBytes, required: false)
        return e
    }

    static func dropCounters(
        _ r: inout StrictJSON
    ) throws(GatewayWireError) -> [GatewayDropCounter] {
        var counters: [GatewayDropCounter] = []
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            guard key == "counters" else {
                throw GatewayWireError(.schema, "$.body: unknown field")
            }
            try r.openArray("$.body.counters")
            var firstElement = true
            while try r.nextElement(first: &firstElement) {
                let index = counters.count
                guard index < GatewayWire.maxDropCounters else {
                    throw invalid("counters", "more than \(GatewayWire.maxDropCounters) entries")
                }
                counters.append(try dropCounter(&r, "$.body.counters[\(index)]"))
            }
        }
        try required(seen, ["counters"])
        var kinds = Set<String>()
        for (index, counter) in counters.enumerated() {
            let field = "counters[\(index)]"
            try Check.identifier("\(field).kind", counter.kind, required: true)
            guard kinds.insert(counter.kind).inserted else {
                throw invalid("\(field).kind", "duplicate kind")
            }
            try Check.count("\(field).packets", counter.packets)
            try Check.time("\(field).firstTs", counter.firstTs, required: false)
            try Check.time("\(field).lastTs", counter.lastTs, required: false)
            if counter.firstTs != 0 && counter.lastTs != 0 && counter.lastTs < counter.firstTs {
                throw invalid("\(field).lastTs", "before firstTs")
            }
        }
        return counters
    }

    private static func dropCounter(
        _ r: inout StrictJSON, _ path: String
    ) throws(GatewayWireError) -> GatewayDropCounter {
        var counter = GatewayDropCounter(kind: "", packets: 0, firstTs: 0, lastTs: 0)
        var seen = Set<String>()
        var first = true
        try r.openObject(path)
        while let key = try r.nextKey(path, first: &first, seen: &seen) {
            switch key {
            case "kind": counter.kind = try r.string("\(path).kind")
            case "packets": counter.packets = try r.uint("\(path).packets")
            case "firstTs": counter.firstTs = try r.int("\(path).firstTs")
            case "lastTs": counter.lastTs = try r.int("\(path).lastTs")
            default: throw GatewayWireError(.schema, "\(path): unknown field")
            }
        }
        for name in ["kind", "packets"] where !seen.contains(name) {
            throw GatewayWireError(.schema, "\(path): missing field \(name)")
        }
        return counter
    }

    static func modelGatewayCeiling(
        _ r: inout StrictJSON
    ) throws(GatewayWireError) -> String {
        var of = ""
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            guard key == "of" else {
                throw GatewayWireError(.schema, "$.body: unknown field")
            }
            of = try r.string("$.body.of")
            try Check.identifier("$.body.of", of, required: false)
        }
        return of
    }

    static func modelCallLimit(_ r: inout StrictJSON) throws(GatewayWireError) -> Int {
        var limit = 0
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            guard key == "limit" else {
                throw GatewayWireError(.schema, "$.body: unknown field")
            }
            limit = Int(clamping: try r.int("$.body.limit"))
        }
        guard (1...GatewayStart.mostModelCalls).contains(limit) else {
            throw GatewayWireError(.schema, "$.body.limit: not a limit from 1 to 1000000")
        }
        return limit
    }

    static func alert(_ r: inout StrictJSON) throws(GatewayWireError) -> GatewayAlert {
        var a = GatewayAlert(
            ts: 0, kind: "", host: "", slot: "", connectionId: 0, exchangeId: 0, detail: "")
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "ts": a.ts = try r.int(path)
            case "kind": a.kind = try r.string(path)
            case "host": a.host = try r.string(path)
            case "slot": a.slot = try r.string(path)
            case "connectionId": a.connectionId = try r.uint(path)
            case "exchangeId": a.exchangeId = try r.uint(path)
            case "detail": a.detail = try r.string(path)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        try required(seen, ["ts", "kind", "host", "detail"])
        try Check.time("ts", a.ts, required: true)
        try oneOf("kind", a.kind, alertKinds)
        try Check.host("host", a.host, required: true)
        try Check.identifier("slot", a.slot, required: false)
        try Check.count("connectionId", a.connectionId)
        try Check.count("exchangeId", a.exchangeId)
        try Check.text("detail", a.detail, GatewayWire.maxReasonBytes, required: true)
        return a
    }

    static let eventKinds: Set<String> = ["system", "user", "assistant", "tool", "context"]
    static let eventOrigins: Set<String> = ["request", "response"]
    static let eventStatuses: Set<String> = ["ok", "error", "running"]
    static let captureParts: Set<String> = [
        "request-headers", "request-body", "response-headers", "response-body",
    ]

    static func event(_ r: inout StrictJSON) throws(GatewayWireError) -> GatewayEvent {
        var e = GatewayEvent(
            ts: 0, kind: "", origin: "", status: "", toolUseId: "", summary: "", attrs: [:],
            text: "", textCut: false)
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "ts": e.ts = try r.int(path)
            case "kind": e.kind = try r.string(path)
            case "origin": e.origin = try r.string(path)
            case "status": e.status = try r.string(path)
            case "toolUseId": e.toolUseId = try r.string(path)
            case "summary": e.summary = try r.string(path)
            case "attrs": e.attrs = try r.attrs(path)
            case "text": e.text = try r.string(path)
            case "textCut": e.textCut = try r.bool(path)
            case "mcpServers": e.mcpServers = try r.mcpServers(path)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        try required(seen, ["ts", "kind", "origin", "status", "summary"])
        try Check.time("ts", e.ts, required: true)
        try oneOf("kind", e.kind, eventKinds)
        try oneOf("origin", e.origin, eventOrigins)
        try oneOf("status", e.status, eventStatuses)
        guard e.toolUseId.utf8.count <= GatewayWire.maxToolUseIDBytes else {
            throw invalid("toolUseId", "longer than \(GatewayWire.maxToolUseIDBytes) bytes")
        }
        guard e.toolUseId.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
            throw invalid("toolUseId", "not printable ASCII")
        }
        guard !e.summary.isEmpty else { throw invalid("summary", "empty") }
        guard e.summary.unicodeScalars.count <= GatewayWire.maxEventSummaryScalars else {
            throw invalid("summary", "longer than \(GatewayWire.maxEventSummaryScalars) characters")
        }
        guard Check.isPrintable(e.summary) else { throw invalid("summary", "control character") }
        guard e.text.utf8.count <= GatewayWire.maxEventTextBytes else {
            throw invalid("text", "longer than \(GatewayWire.maxEventTextBytes) bytes")
        }
        try contextKeys(e, listSent: seen.contains("mcpServers"))
        return e
    }

    /// The keys, checked as `event.go` checks them: `requestClass` is text and
    /// one of the classes; `mcpServers` only on a `context` event, within the bounds of
    /// `MCPServerUse.violation`, summing to `mcpToolDefsBytes`.
    static func contextKeys(_ e: GatewayEvent, listSent: Bool) throws(GatewayWireError) {
        switch e.attrs[TraceKeys.requestClass] {
        case nil: break
        case .string(let text)?:
            guard RequestClass(rawValue: text) != nil else {
                throw invalid("attrs", "\(TraceKeys.requestClass) is not a known class")
            }
        case .int?: throw invalid("attrs", "\(TraceKeys.requestClass) is not text")
        }
        switch e.attrs[TraceKeys.cacheState] {
        case nil: break
        case .string(let text)?:
            guard TraceKeys.cacheStates.contains(text) else {
                throw invalid("attrs", "\(TraceKeys.cacheState) is not a known state")
            }
        case .int?: throw invalid("attrs", "\(TraceKeys.cacheState) is not text")
        }
        for key in TraceKeys.cacheDetailInts + TraceKeys.foldInts {
            if case .string? = e.attrs[key] { throw invalid("attrs", "\(key) is not a number") }
        }
        switch e.attrs[TraceKeys.foldReason] {
        case nil: break
        case .string(let text)?:
            guard TraceKeys.foldReasons.contains(text) else {
                throw invalid("attrs", "\(TraceKeys.foldReason) is not a known word")
            }
        case .int?: throw invalid("attrs", "\(TraceKeys.foldReason) is not text")
        }
        guard listSent else { return }
        guard e.kind == "context" else { throw invalid("mcpServers", "only on a context event") }
        var total: Int64?
        if case .int(let n)? = e.attrs[TraceKeys.mcpToolDefsBytes] { total = n }
        if let rule = MCPServerUse.violation(of: e.mcpServers, total: total) {
            throw invalid("mcpServers", rule)
        }
    }

    static func capture(_ r: inout StrictJSON) throws(GatewayWireError) -> GatewayCapture {
        var c = GatewayCapture(exchange: 0, part: "", seq: 0, data: [], last: false, cut: false)
        var version: Int64 = 0
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            let path = "$.body.\(key)"
            switch key {
            case "version": version = try r.int(path)
            case "exchange": c.exchange = try r.uint(path)
            case "part": c.part = try r.string(path)
            case "seq":
                let value = try r.int(path)
                guard (0...GatewayWire.maxSafeInteger).contains(value) else {
                    throw invalid("seq", "not from 0 to 2^53 - 1")
                }
                c.seq = Int(value)
            case "size":
                c.size = try r.uint(path)
                try Check.count("size", c.size)
            case "sha384": c.sha384 = try r.string(path)
            case "data": c.data = try r.base64(path, maxDecoded: GatewayWire.maxCaptureChunkBytes)
            case "last": c.last = try r.bool(path)
            case "cut": c.cut = try r.bool(path)
            default: throw GatewayWireError(.schema, "$.body: unknown field")
            }
        }
        try required(seen, ["version", "exchange", "part", "seq", "data", "last", "cut"])
        guard version == GatewayWire.captureVersion else {
            throw invalid("version", "not \(GatewayWire.captureVersion)")
        }
        guard c.exchange != 0 else { throw invalid("exchange", "zero") }
        try Check.count("exchange", c.exchange)
        try oneOf("part", c.part, captureParts)
        guard !c.data.isEmpty || c.last else {
            throw invalid("data", "empty and not the last chunk")
        }
        // The size and the digest of the whole part come on its last chunk, and only there.
        if c.last {
            guard seen.contains("size") else { throw invalid("size", "missing on the last chunk") }
            guard c.sha384.utf8.count == GatewayWire.captureDigestHexBytes,
                c.sha384.utf8.allSatisfy({
                    (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
                })
            else {
                throw invalid(
                    "sha384", "not \(GatewayWire.captureDigestHexBytes) lowercase hex digits")
            }
            guard c.size >= UInt64(c.data.count) else {
                throw invalid("size", "smaller than the last chunk")
            }
        } else if seen.contains("size") || seen.contains("sha384") {
            throw invalid("sha384", "size and digest belong to the last chunk only")
        }
        return c
    }

    static func caCertificate(_ r: inout StrictJSON) throws(GatewayWireError) -> String {
        var pem: String?
        var seen = Set<String>()
        var first = true
        try r.openObject("$.body")
        while let key = try r.nextKey("$.body", first: &first, seen: &seen) {
            guard key == "certificate" else {
                throw GatewayWireError(.schema, "$.body: unknown field")
            }
            pem = try r.string("$.body.certificate")
        }
        guard let pem else { throw GatewayWireError(.schema, "$.body: missing field certificate") }
        guard !pem.isEmpty else { throw invalid("certificate", "empty") }
        guard pem.utf8.count <= GatewayWire.maxCertificateBytes else {
            throw invalid("certificate", "longer than \(GatewayWire.maxCertificateBytes) bytes")
        }
        guard let certificate = certificate(pem) else {
            throw invalid("certificate", "not exactly one PEM certificate")
        }
        guard isCA(certificate) else { throw invalid("certificate", "not a CA certificate") }
        guard isP256(certificate) else {
            throw invalid("certificate", "not for an ECDSA P-256 key")
        }
        return pem
    }

    private static let pemHeader = "-----BEGIN CERTIFICATE-----\n"
    private static let pemFooter = "-----END CERTIFICATE-----\n"

    /// The certificate of exactly one PEM block in the canonical form `pem.EncodeToMemory`
    /// writes: no text around it, no PEM headers, lines of 64 characters.
    static func certificate(_ pem: String) -> SecCertificate? {
        guard pem.hasPrefix(pemHeader), pem.hasSuffix(pemFooter),
            pem.utf8.count > pemHeader.utf8.count + pemFooter.utf8.count
        else { return nil }
        let middle = pem.dropFirst(pemHeader.count).dropLast(pemFooter.count)
        let text = middle.replacingOccurrences(of: "\n", with: "")
        guard let der = Data(base64Encoded: text), !der.isEmpty else { return nil }
        let canonical =
            pemHeader
            + der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
            + "\n" + pemFooter
        guard canonical == pem else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }

    private static func isP256(_ certificate: SecCertificate) -> Bool {
        guard let key = SecCertificateCopyKey(certificate),
            let attributes = SecKeyCopyAttributes(key) as? [String: Any],
            let type = attributes[kSecAttrKeyType as String] as? String,
            type == (kSecAttrKeyTypeECSECPrimeRandom as String)
        else { return false }
        let bits = attributes[kSecAttrKeySizeInBits as String] as? Int
        return bits == 256
    }

    /// True when the basic constraints say the certificate is a CA.
    private static func isCA(_ certificate: SecCertificate) -> Bool {
        let keys = [kSecOIDBasicConstraints] as CFArray
        guard let values = SecCertificateCopyValues(certificate, keys, nil) as? [String: Any],
            let constraints = values[kSecOIDBasicConstraints as String] as? [String: Any],
            let entries = constraints[kSecPropertyKeyValue as String] as? [[String: Any]]
        else { return false }
        for entry in entries {
            let label = entry[kSecPropertyKeyLabel as String] as? String
            let value = entry[kSecPropertyKeyValue as String] as? String
            if label == "Certificate Authority" { return value == "Yes" }
        }
        return false
    }

    private static func required(
        _ seen: Set<String>, _ names: [String]
    ) throws(GatewayWireError) {
        for name in names where !seen.contains(name) {
            throw GatewayWireError(.schema, "$.body: missing field \(name)")
        }
    }

    private static func oneOf(
        _ field: String, _ value: String, _ allowed: Set<String>
    ) throws(GatewayWireError) {
        guard allowed.contains(value) else {
            throw invalid(field, "not one of \(allowed.sorted().joined(separator: ", "))")
        }
    }

    private static func invalid(_ field: String, _ rule: String) -> GatewayWireError {
        GatewayWireError(.invalid, "\(field): \(rule)")
    }
}

// MARK: Field checks

/// The field checks of `limits.go`, kept in step with it.
enum Check {
    static func invalid(_ field: String, _ rule: String) -> GatewayWireError {
        GatewayWireError(.invalid, "\(field): \(rule)")
    }

    /// No control character and no line or paragraph separator.
    static func isPrintable(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return !(v < 0x20 || v == 0x7f || (v >= 0x80 && v < 0xa0) || v == 0x2028 || v == 0x2029)
        }
    }

    static func text(
        _ field: String, _ text: String, _ max: Int, required: Bool
    ) throws(GatewayWireError) {
        if text.isEmpty {
            if required { throw invalid(field, "empty") }
            return
        }
        guard text.utf8.count <= max else { throw invalid(field, "longer than \(max) bytes") }
        guard isPrintable(text) else { throw invalid(field, "control character") }
    }

    private static func isLowerAlnum(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
    }

    /// `^[a-z0-9][a-z0-9-]*$`.
    static func isIdentifier(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard let first = bytes.first, isLowerAlnum(first) else { return false }
        return bytes.allSatisfy { isLowerAlnum($0) || $0 == 0x2D }
    }

    static func identifier(
        _ field: String, _ text: String, required: Bool
    ) throws(GatewayWireError) {
        if text.isEmpty {
            if required { throw invalid(field, "empty") }
            return
        }
        guard text.utf8.count <= GatewayWire.maxIdentifierBytes else {
            throw invalid(field, "longer than \(GatewayWire.maxIdentifierBytes) bytes")
        }
        guard isIdentifier(text) else { throw invalid(field, "not in the allowed form") }
    }

    /// `^[A-Z]+$`, at most 16 bytes, required.
    static func method(_ field: String, _ text: String) throws(GatewayWireError) {
        guard !text.isEmpty else { throw invalid(field, "empty") }
        guard text.utf8.count <= GatewayWire.maxMethodBytes else {
            throw invalid(field, "longer than \(GatewayWire.maxMethodBytes) bytes")
        }
        guard text.utf8.allSatisfy({ $0 >= 0x41 && $0 <= 0x5A }) else {
            throw invalid(field, "not in the allowed form")
        }
    }

    /// The token grammar of RFC 9110, lower case.
    static func isHeaderNameByte(_ b: UInt8) -> Bool {
        isLowerAlnum(b) || Array("!#$%&'*+.^_|~-".utf8).contains(b)
    }

    /// One label of `hostPatternRE`: `[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?`.
    private static func isLabel(_ label: ArraySlice<UInt8>) -> Bool {
        guard let first = label.first, let last = label.last, label.count <= 63,
            isLowerAlnum(first), isLowerAlnum(last)
        else { return false }
        return label.allSatisfy { isLowerAlnum($0) || $0 == 0x2D }
    }

    /// The policy's name rules: not `localhost` or a name under it, and a last label that a
    /// resolver cannot read as a number.
    private static func isHostName(_ labels: [ArraySlice<UInt8>]) -> Bool {
        let name = labels.map { String(decoding: $0, as: UTF8.self) }
        if name.last == "localhost" { return false }
        guard let last = labels.last else { return false }
        if last.starts(with: Array("0x".utf8)) {
            return !last.dropFirst(2).allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66)
            }
        }
        return !last.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// An exact name, or `*.` and a name (`checkHostPattern`).
    static func isHostPattern(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= GatewayWire.maxHostBytes else { return false }
        var bytes = Array(text.utf8)[...]
        if bytes.starts(with: Array("*.".utf8)) { bytes = bytes.dropFirst(2) }
        let labels = bytes.split(separator: 0x2E, omittingEmptySubsequences: false)
        guard labels.allSatisfy(isLabel) else { return false }
        return isHostName(labels)
    }

    /// A host seen on a request: a name, or an IP address in canonical form with no zone.
    static func host(_ field: String, _ text: String, required: Bool) throws(GatewayWireError) {
        if text.isEmpty {
            if required { throw invalid(field, "empty") }
            return
        }
        guard text.utf8.count <= GatewayWire.maxHostBytes else {
            throw invalid(field, "longer than \(GatewayWire.maxHostBytes) bytes")
        }
        if text.hasPrefix("*.") { throw invalid(field, "a pattern is not a host") }
        if let canonical = IPText.canonical(text) {
            guard canonical == text else {
                throw invalid(field, "not an IP address in canonical form")
            }
            return
        }
        guard isHostPattern(text) else { throw invalid(field, "not in the allowed form") }
    }

    static func address(_ field: String, _ text: String) throws(GatewayWireError) {
        if text.isEmpty { return }
        guard text.utf8.count <= GatewayWire.maxAddressBytes else {
            throw invalid(field, "longer than \(GatewayWire.maxAddressBytes) bytes")
        }
        guard IPText.canonical(text) == text else {
            throw invalid(field, "not an IP address in canonical form")
        }
    }

    static func requestPath(_ field: String, _ text: String) throws(GatewayWireError) {
        try self.text(field, text, GatewayWire.maxPathBytes, required: true)
        if text == "*" { return }
        guard text.hasPrefix("/"), !text.utf8.contains(where: { $0 == 0x20 || $0 == 0x09 }) else {
            throw invalid(field, "not an origin-form path")
        }
    }

    /// `^/(([^/*\s]+|\*)/)*([^/*\s]*|\*|\*\*)$`, where `\s` is ASCII white space.
    static func isPathPattern(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.first == 0x2F else { return false }
        let segments = bytes.dropFirst().split(separator: 0x2F, omittingEmptySubsequences: false)
        let space: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0C, 0x0D]
        func plain(_ s: ArraySlice<UInt8>) -> Bool {
            !s.contains(0x2A) && !s.contains(where: { space.contains($0) })
        }
        for (index, segment) in segments.enumerated() {
            let isLast = index == segments.count - 1
            if isLast {
                if segment.elementsEqual([0x2A]) || segment.elementsEqual([0x2A, 0x2A]) {
                    continue
                }
                guard plain(segment) else { return false }
            } else {
                if segment.elementsEqual([0x2A]) { continue }
                guard !segment.isEmpty, plain(segment) else { return false }
            }
        }
        return true
    }

    /// A CIDR range whose host bits are zero.
    static func isMaskedCIDR(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let bits = Int(parts[1]), String(bits) == parts[1],
            let bytes = IPText.bytes(String(parts[0])),
            IPText.canonical(String(parts[0])) == String(parts[0]),
            bits >= 0, bits <= bytes.count * 8
        else { return false }
        for index in 0..<bytes.count {
            let kept = max(0, min(8, bits - index * 8))
            let mask: UInt8 = kept == 0 ? 0 : UInt8(truncatingIfNeeded: 0xFF << (8 - kept))
            if bytes[index] & ~mask != 0 { return false }
        }
        return true
    }

    static func port(_ field: String, _ port: Int) throws(GatewayWireError) {
        if port == 0 { return }
        guard (1...65535).contains(port) else {
            throw invalid(field, "not a port from 1 to 65535")
        }
    }

    static func count(_ field: String, _ value: UInt64) throws(GatewayWireError) {
        guard value <= UInt64(GatewayWire.maxSafeInteger) else {
            throw invalid(field, "above 2^53 - 1")
        }
    }

    static func time(_ field: String, _ value: Int64, required: Bool) throws(GatewayWireError) {
        if value == 0 && !required { return }
        guard value > 0, value <= GatewayWire.maxSafeInteger else {
            throw invalid(field, "not a time in microseconds since 1970")
        }
    }
}

/// IP addresses in text, in the canonical form of Go's `netip.Addr.String`.
enum IPText {
    /// The address bytes: 4 for IPv4, 16 for IPv6. nil when `text` is neither, or has a zone.
    static func bytes(_ text: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            return withUnsafeBytes(of: &v4) { Array($0) }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { Array($0) }
        }
        return nil
    }

    /// The canonical text of an address, or nil when `text` is not one.
    static func canonical(_ text: String) -> String? {
        guard let bytes = bytes(text) else { return nil }
        if bytes.count == 4 { return bytes.map(String.init).joined(separator: ".") }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return "::ffff:" + bytes[12...].map(String.init).joined(separator: ".")
        }
        let words = (0..<8).map { UInt16(bytes[$0 * 2]) << 8 | UInt16(bytes[$0 * 2 + 1]) }
        // RFC 5952: the first longest run of two or more zero words becomes "::".
        var bestStart = -1
        var bestLength = 0
        var index = 0
        while index < 8 {
            if words[index] == 0 {
                var end = index
                while end < 8 && words[end] == 0 { end += 1 }
                if end - index > bestLength {
                    bestStart = index
                    bestLength = end - index
                }
                index = end
            } else {
                index += 1
            }
        }
        if bestLength < 2 { bestStart = -1 }
        var out = ""
        index = 0
        while index < 8 {
            if index == bestStart {
                out += "::"
                index += bestLength
                continue
            }
            if !out.isEmpty && !out.hasSuffix(":") { out += ":" }
            out += String(words[index], radix: 16)
            index += 1
        }
        return out
    }
}

// MARK: Strict JSON

/// A reader of one JSON text that the typed decoders drive field by field, so a frame is refused
/// at the first unknown field or wrong type without reading the rest. It builds no
/// tree. The input is already valid UTF-8.
struct StrictJSON {
    private let bytes: [UInt8]
    private var index: Int
    private let endIndex: Int
    private var depth: Int

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
        self.index = 0
        self.endIndex = bytes.count
        self.depth = 0
    }

    /// A reader of the value at `range`, nested `depth` levels deep in its frame.
    init(_ bytes: [UInt8], range: Range<Int>, depth: Int) {
        self.bytes = bytes
        self.index = range.lowerBound
        self.endIndex = range.upperBound
        self.depth = depth
    }

    private static func schema(_ path: String, _ rule: String) -> GatewayWireError {
        GatewayWireError(.schema, "\(path): \(rule)")
    }

    private static let invalidJSON = GatewayWireError(.schema, "$: invalid JSON")

    private mutating func skipSpace() {
        while index < endIndex {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    private mutating func peek() -> UInt8? {
        skipSpace()
        return index < endIndex ? bytes[index] : nil
    }

    private mutating func literal(_ text: String) -> Bool {
        let expected = Array(text.utf8)
        guard index + expected.count <= endIndex,
            bytes[index..<(index + expected.count)].elementsEqual(expected)
        else { return false }
        index += expected.count
        return true
    }

    /// Refuses null and a value of another JSON type before a typed read.
    private mutating func expectStart(
        _ path: String, _ want: String, _ accepts: (UInt8) -> Bool
    ) throws(GatewayWireError) -> UInt8 {
        guard let next = peek() else { throw Self.invalidJSON }
        if next == 0x6E {
            guard literal("null") else { throw Self.invalidJSON }
            throw Self.schema(path, "null refused")
        }
        guard accepts(next) else {
            try skipAny()
            throw Self.schema(path, "want \(want)")
        }
        return next
    }

    mutating func openObject(_ path: String) throws(GatewayWireError) {
        _ = try expectStart(path, "an object") { $0 == 0x7B }
        try enter()
        index += 1
    }

    mutating func openArray(_ path: String) throws(GatewayWireError) {
        _ = try expectStart(path, "an array") { $0 == 0x5B }
        try enter()
        index += 1
    }

    private mutating func enter() throws(GatewayWireError) {
        depth += 1
        guard depth <= GatewayWire.maxDepth else {
            throw Self.schema("$", "nesting deeper than \(GatewayWire.maxDepth)")
        }
    }

    /// The next key of the object, or nil at its end. Refuses a duplicate key.
    mutating func nextKey(
        _ path: String, first: inout Bool, seen: inout Set<String>
    ) throws(GatewayWireError) -> String? {
        guard let next = peek() else { throw Self.invalidJSON }
        if next == 0x7D {
            index += 1
            depth -= 1
            return nil
        }
        if !first {
            guard next == 0x2C else { throw Self.invalidJSON }
            index += 1
        }
        first = false
        guard peek() == 0x22 else { throw Self.invalidJSON }
        let key = try rawString()
        guard peek() == 0x3A else { throw Self.invalidJSON }
        index += 1
        guard seen.insert(key).inserted else { throw Self.schema(path, "duplicate key") }
        return key
    }

    /// True when the array has another element.
    mutating func nextElement(first: inout Bool) throws(GatewayWireError) -> Bool {
        guard let next = peek() else { throw Self.invalidJSON }
        if next == 0x5D {
            index += 1
            depth -= 1
            return false
        }
        if !first {
            guard next == 0x2C else { throw Self.invalidJSON }
            index += 1
        }
        first = false
        return true
    }

    mutating func string(_ path: String) throws(GatewayWireError) -> String {
        _ = try expectStart(path, "a string") { $0 == 0x22 }
        return try rawString()
    }

    /// A string as its UTF-8 bytes, for a secret: the buffer is sized once, so no copy of the
    /// value is left behind by a growing array. The caller zeroes it.
    mutating func secretBytes(_ path: String) throws(GatewayWireError) -> [UInt8] {
        _ = try expectStart(path, "a string") { $0 == 0x22 }
        return try rawStringBytes(reserve: true)
    }

    mutating func int(_ path: String) throws(GatewayWireError) -> Int64 {
        let text = try integerText(path)
        guard let value = Int64(text) else { throw Self.schema(path, "want an integer in range") }
        return value
    }

    mutating func uint(_ path: String) throws(GatewayWireError) -> UInt64 {
        let text = try integerText(path)
        guard !text.hasPrefix("-"), let value = UInt64(text) else {
            throw Self.schema(path, "want a non-negative integer in range")
        }
        return value
    }

    private mutating func integerText(_ path: String) throws(GatewayWireError) -> String {
        _ = try expectStart(path, "an integer") { $0 == 0x2D || ($0 >= 0x30 && $0 <= 0x39) }
        let number = try rawNumber()
        guard !number.isFraction else { throw Self.schema(path, "want an integer in range") }
        return number.text
    }

    /// Skips one value of any type and returns its byte range. Checks its syntax and its
    /// depth only.
    mutating func skipValue(_ path: String) throws(GatewayWireError) -> Range<Int> {
        guard let next = peek() else { throw Self.invalidJSON }
        if next == 0x6E {
            guard literal("null") else { throw Self.invalidJSON }
            throw Self.schema(path, "null refused")
        }
        let start = index
        try skipAny()
        return start..<index
    }

    private mutating func skipAny() throws(GatewayWireError) {
        guard let next = peek() else { throw Self.invalidJSON }
        switch next {
        case 0x7B:
            try enter()
            index += 1
            var first = true
            while true {
                guard let c = peek() else { throw Self.invalidJSON }
                if c == 0x7D {
                    index += 1
                    depth -= 1
                    return
                }
                if !first {
                    guard c == 0x2C else { throw Self.invalidJSON }
                    index += 1
                }
                first = false
                guard peek() == 0x22 else { throw Self.invalidJSON }
                _ = try rawString()
                guard peek() == 0x3A else { throw Self.invalidJSON }
                index += 1
                try skipAny()
            }
        case 0x5B:
            try enter()
            index += 1
            var first = true
            while try nextElement(first: &first) { try skipAny() }
        case 0x22:
            _ = try rawString()
        case 0x74:
            guard literal("true") else { throw Self.invalidJSON }
        case 0x66:
            guard literal("false") else { throw Self.invalidJSON }
        case 0x6E:
            guard literal("null") else { throw Self.invalidJSON }
        default:
            _ = try rawNumber()
        }
    }

    /// Only white space may follow the value.
    mutating func end() throws(GatewayWireError) {
        skipSpace()
        guard index == endIndex else { throw Self.schema("$", "trailing bytes after the value") }
    }

    /// A number in JSON grammar: `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`.
    private mutating func rawNumber() throws(GatewayWireError) -> (text: String, isFraction: Bool) {
        let start = index
        func digit(_ i: Int) -> Bool { i < endIndex && bytes[i] >= 0x30 && bytes[i] <= 0x39 }
        if index < endIndex && bytes[index] == 0x2D { index += 1 }
        guard digit(index) else { throw Self.invalidJSON }
        if bytes[index] == 0x30 {
            index += 1
        } else {
            while digit(index) { index += 1 }
        }
        var isFraction = false
        if index < endIndex && bytes[index] == 0x2E {
            index += 1
            guard digit(index) else { throw Self.invalidJSON }
            while digit(index) { index += 1 }
            isFraction = true
        }
        if index < endIndex && (bytes[index] == 0x65 || bytes[index] == 0x45) {
            index += 1
            if index < endIndex && (bytes[index] == 0x2B || bytes[index] == 0x2D) { index += 1 }
            guard digit(index) else { throw Self.invalidJSON }
            while digit(index) { index += 1 }
            isFraction = true
        }
        return (String(decoding: bytes[start..<index], as: UTF8.self), isFraction)
    }

    /// A string at `index`, which holds the opening quote. Refuses a raw control character, a
    /// bad escape and a lone surrogate.
    private mutating func rawString() throws(GatewayWireError) -> String {
        String(decoding: try rawStringBytes(reserve: false), as: UTF8.self)
    }

    private mutating func rawStringBytes(reserve: Bool) throws(GatewayWireError) -> [UInt8] {
        index += 1
        var out: [UInt8] = []
        if reserve { out.reserveCapacity(endIndex - index) }
        while true {
            guard index < endIndex else { throw Self.invalidJSON }
            let c = bytes[index]
            index += 1
            switch c {
            case 0x22:
                return out
            case 0x5C:
                guard index < endIndex else { throw Self.invalidJSON }
                let e = bytes[index]
                index += 1
                switch e {
                case 0x22, 0x5C, 0x2F: out.append(e)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0C)
                case 0x6E: out.append(0x0A)
                case 0x72: out.append(0x0D)
                case 0x74: out.append(0x09)
                case 0x75:
                    var scalar = try hex4()
                    if (0xD800...0xDBFF).contains(scalar) {
                        guard literal("\\u") else { throw Self.invalidJSON }
                        let low = try hex4()
                        guard (0xDC00...0xDFFF).contains(low) else { throw Self.invalidJSON }
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    } else if (0xDC00...0xDFFF).contains(scalar) {
                        throw Self.invalidJSON
                    }
                    guard let value = Unicode.Scalar(scalar) else { throw Self.invalidJSON }
                    out.append(contentsOf: Array(String(Character(value)).utf8))
                default:
                    throw Self.invalidJSON
                }
            case 0..<0x20:
                throw Self.invalidJSON
            default:
                out.append(c)
            }
        }
    }

    private mutating func hex4() throws(GatewayWireError) -> UInt32 {
        guard index + 4 <= endIndex else { throw Self.invalidJSON }
        var value: UInt32 = 0
        for _ in 0..<4 {
            let c = bytes[index]
            index += 1
            let digit: UInt8
            switch c {
            case 0x30...0x39: digit = c - 0x30
            case 0x61...0x66: digit = c - 0x61 + 10
            case 0x41...0x46: digit = c - 0x41 + 10
            default: throw Self.invalidJSON
            }
            value = value << 4 | UInt32(digit)
        }
        return value
    }
}

// MARK: Strict JSON readers of the event and capture records

extension StrictJSON {
    mutating func bool(_ path: String) throws(GatewayWireError) -> Bool {
        let next = try expectStart(path, "a boolean") { $0 == 0x74 || $0 == 0x66 }
        if next == 0x74 {
            guard literal("true") else { throw GatewayWireError(.schema, "$: invalid JSON") }
            return true
        }
        guard literal("false") else { throw GatewayWireError(.schema, "$: invalid JSON") }
        return false
    }

    /// The attrs object: at most 32 entries, keys of `[A-Za-z0-9_]` up to 64 bytes, no duplicate
    /// key, and values that are strings up to 1024 bytes or whole numbers from 0 to 2^63-1. Null,
    /// booleans, objects, arrays, fractions, exponents, negative numbers and `-0` are refused.
    mutating func attrs(_ path: String) throws(GatewayWireError) -> [String: GatewayAttr] {
        var out: [String: GatewayAttr] = [:]
        var seen = Set<String>()
        var first = true
        try openObject(path)
        while let key = try nextKey(path, first: &first, seen: &seen) {
            guard seen.count <= GatewayWire.maxEventAttrs else {
                throw GatewayWireError(.schema, "\(path): more than 32 entries")
            }
            let bytes = key.utf8
            guard !bytes.isEmpty, bytes.count <= GatewayWire.maxAttrKeyBytes,
                bytes.allSatisfy({
                    ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A)
                        || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F
                })
            else { throw GatewayWireError(.schema, "\(path): a key is not in the allowed form") }
            guard let next = peek() else { throw GatewayWireError(.schema, "$: invalid JSON") }
            if next == 0x22 {
                let value = try rawString()
                guard value.utf8.count <= GatewayWire.maxAttrValueBytes else {
                    throw GatewayWireError(.schema, "\(path): a value is longer than 1024 bytes")
                }
                out[key] = .string(value)
            } else if next == 0x2D || (next >= 0x30 && next <= 0x39) {
                let number = try rawNumber()
                guard !number.isFraction, !number.text.hasPrefix("-"),
                    let value = Int64(number.text)
                else {
                    throw GatewayWireError(
                        .schema, "\(path): a number is not a whole number from 0 to 2^63-1")
                }
                out[key] = .int(value)
            } else {
                throw GatewayWireError(.schema, "\(path): a value is not a string or a number")
            }
        }
        return out
    }

    /// The `mcpServers` array: at most `MCPServerUse.maxCount` objects of exactly `server` (a
    /// string), `tools` and `bytes` (integers). The count is checked before an entry is read, so
    /// a long list stops early. The bounds of the values are checked by `contextKeys`.
    mutating func mcpServers(_ path: String) throws(GatewayWireError) -> [MCPServerUse] {
        var out: [MCPServerUse] = []
        var first = true
        try openArray(path)
        while try nextElement(first: &first) {
            guard out.count < MCPServerUse.maxCount else {
                throw GatewayWireError(
                    .invalid, "mcpServers: more than \(MCPServerUse.maxCount) entries")
            }
            let at = "\(path)[\(out.count)]"
            var group = MCPServerUse(server: "", tools: 0, bytes: 0)
            var seen = Set<String>()
            var firstKey = true
            try openObject(at)
            while let key = try nextKey(at, first: &firstKey, seen: &seen) {
                switch key {
                case "server": group.server = try string("\(at).server")
                case "tools": group.tools = try int("\(at).tools")
                case "bytes": group.bytes = try int("\(at).bytes")
                default: throw GatewayWireError(.schema, "\(at): unknown field")
                }
            }
            for name in ["server", "tools", "bytes"] where !seen.contains(name) {
                throw GatewayWireError(.schema, "\(at): missing field \(name)")
            }
            out.append(group)
        }
        return out
    }

    /// A string of canonical standard base64 (padded, no line breaks, no stray bits) that decodes
    /// to at most `maxDecoded` bytes. The length is checked before anything is decoded.
    mutating func base64(
        _ path: String, maxDecoded: Int
    ) throws(GatewayWireError) -> [UInt8] {
        let text = try string(path)
        guard text.utf8.count <= (maxDecoded + 2) / 3 * 4 else {
            throw GatewayWireError(.schema, "\(path): longer than \(maxDecoded) bytes decoded")
        }
        let bytes = Array(text.utf8)
        let alphabet = bytes.dropLast(2).allSatisfy(Self.isBase64Byte)
        guard bytes.count % 4 == 0, alphabet,
            let data = Data(base64Encoded: text), data.base64EncodedString() == text
        else { throw GatewayWireError(.schema, "\(path): not canonical standard base64") }
        guard data.count <= maxDecoded else {
            throw GatewayWireError(.schema, "\(path): longer than \(maxDecoded) bytes decoded")
        }
        return Array(data)
    }

    private static func isBase64Byte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
            || b == 0x2B || b == 0x2F
    }
}

// MARK: Rate limit

/// The record budget of one run. Each frame reserves its share; the reader waits
/// the time this returns before it decodes the frame.
final class RecordPacer: Sendable {
    private struct State {
        var frames: Double
        var bytes: Double
        var last: ContinuousClock.Instant
    }

    private let state: Mutex<State>
    private let framesPerSecond: Double
    private let frameBurst: Double
    private let bytesPerSecond: Double
    private let byteBurst: Double

    init(
        framesPerSecond: Double = GatewayWire.recordsPerSecond,
        frameBurst: Double = GatewayWire.recordBurst,
        bytesPerSecond: Double = GatewayWire.recordBytesPerSecond,
        byteBurst: Double = GatewayWire.recordByteBurst
    ) {
        self.framesPerSecond = framesPerSecond
        self.frameBurst = frameBurst
        self.bytesPerSecond = bytesPerSecond
        self.byteBurst = byteBurst
        state = Mutex(State(frames: frameBurst, bytes: byteBurst, last: .now))
    }

    /// Reserves one frame of `size` bytes and returns how long to wait before it is read.
    func reserve(bytes size: Int) -> Duration {
        state.withLock { state in
            let now = ContinuousClock.now
            let elapsed = now - state.last
            let seconds =
                Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            state.last = now
            state.frames = min(frameBurst, state.frames + seconds * framesPerSecond) - 1
            state.bytes = min(byteBurst, state.bytes + seconds * bytesPerSecond) - Double(size)
            let wait = max(0, -state.frames / framesPerSecond, -state.bytes / bytesPerSecond)
            return .nanoseconds(Int64(wait * 1e9))
        }
    }
}
