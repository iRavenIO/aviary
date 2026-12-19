import Foundation

/// One step of the agent browser as a `browser` event (agent browser ruling R11). Host only:
/// the daemon writes it from the guest proxy's `browserEvent`; source `host.vm`, trust `host`.
/// It holds the attributes of R11 and nothing else. The value of an `Input.insertText` or a
/// `DOM.setFileInputFiles` command has no field here, so it can never be stored: building a
/// step from attributes drops any other key, and reading an event refuses one.
public struct BrowserStep: Sendable, Equatable {
    /// Who did it.
    public enum Actor: String, Sendable, Codable, CaseIterable {
        case agent, person
    }

    /// The keys of the event's `attrs`, and no others.
    public enum Key {
        public static let actor = "actor"
        public static let method = "method"
        public static let target = "target"
        public static let url = "url"
        public static let detail = "detail"

        public static let all: Set<String> = [actor, method, target, url, detail]
    }

    /// The longest `method` (a CDP method such as `Page.navigate`, or `secret typed`), in bytes.
    public static let maxMethodBytes = 64
    /// The longest `target` (a page target id), in bytes.
    public static let maxTargetBytes = 128
    /// The longest `url`, in bytes.
    public static let maxURLBytes = 2048
    /// The longest `detail`, in bytes.
    public static let maxDetailBytes = 200
    /// The source every `browser` event has.
    public static let source = EventSource.hostVM

    public var actor: Actor
    public var method: String
    public var target: String?
    public var url: String?
    public var detail: String?

    public init(
        actor: Actor, method: String, target: String? = nil, url: String? = nil,
        detail: String? = nil
    ) {
        self.actor = actor
        self.method = method
        self.target = target
        self.url = url
        self.detail = detail
    }

    /// A step from loose attributes. Only the keys of R11 are taken; any other key, such as
    /// `text` or `files`, is dropped. Nil when `method` is missing or a value is not a string.
    public init?(actor: Actor, attributes: [String: RecordJSON]) {
        guard case .string(let method)? = attributes[Key.method] else { return nil }
        func text(_ key: String) -> String?? {
            switch attributes[key] {
            case nil: return .some(nil)
            case .string(let value)?: return .some(value)
            default: return nil
            }
        }
        guard let target = text(Key.target), let url = text(Key.url), let detail = text(Key.detail)
        else { return nil }
        self.init(actor: actor, method: method, target: target, url: url, detail: detail)
    }

    /// The fixed summary of a step, made from the actor and the method only.
    public var summary: String {
        Event.truncatedSummary("Browser \(actor.rawValue) \(method)")
    }

    /// Nil when the step keeps every bound; else the rule it breaks.
    public var violation: String? {
        guard Self.isValidMethod(method) else { return "the method is not in the allowed form" }
        if let target, !Self.isOneLine(target, maxBytes: Self.maxTargetBytes) {
            return "the target is not one short line"
        }
        if let url, !Self.isOneLine(url, maxBytes: Self.maxURLBytes) {
            return "the url is not one short line"
        }
        if let detail, !Self.isOneLine(detail, maxBytes: Self.maxDetailBytes) {
            return "the detail is not one short line"
        }
        return nil
    }

    /// 1 to `maxMethodBytes` bytes of ASCII letters, digits, `.`, `_`, `-` and spaces, not
    /// starting with a space: `Page.navigate`, `Input.dispatchMouseEvent`, `secret typed`.
    public static func isValidMethod(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard (1...maxMethodBytes).contains(bytes.count), bytes[0] != 0x20 else { return false }
        return bytes.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D || $0 == 0x20
        }
    }

    private static func isOneLine(_ text: String, maxBytes: Int) -> Bool {
        let bytes = text.utf8
        return !bytes.isEmpty && bytes.count <= maxBytes
            && !text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// The event of this step for run `runId` at `ts`, or nil when the step breaks a bound.
    public func event(runId: RunID, at ts: EpochMicroseconds) -> Event? {
        guard violation == nil else { return nil }
        var attrs: [String: RecordJSON] = [
            Key.actor: .string(actor.rawValue), Key.method: .string(method),
        ]
        if let target { attrs[Key.target] = .string(target) }
        if let url { attrs[Key.url] = .string(url) }
        if let detail { attrs[Key.detail] = .string(detail) }
        return Event(
            runId: runId, id: 0, ts: ts, kind: .browser, source: Self.source, trust: .host,
            summary: summary, status: .ok, attrs: .object(attrs))
    }

    /// Reads a `browser` event strictly: the kind, source and trust of the host, no blobs, no
    /// parent and no tool id, exactly the allowed keys, and the fixed summary. Anything else,
    /// such as an extra text field, gives nil.
    public init?(event: Event) {
        guard event.kind == .browser, event.source == Self.source, event.trust == .host,
            event.blobs == nil, event.toolUseId == nil, event.parentId == nil,
            event.status == .ok, case .object(let attrs)? = event.attrs,
            Set(attrs.keys).isSubset(of: Key.all),
            case .string(let actorText)? = attrs[Key.actor], let actor = Actor(rawValue: actorText),
            let step = BrowserStep(actor: actor, attributes: attrs),
            step.violation == nil, event.summary == step.summary
        else { return nil }
        self = step
    }
}
