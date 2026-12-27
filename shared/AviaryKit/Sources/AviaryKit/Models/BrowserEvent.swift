import Foundation

/// One step of the agent browser as a `browser` event.
/// Source `host.vm`. A step the guest proxy reports has trust `guest-root` and actor
/// `agent` only; a step of the person, written by the daemon from the calls it relays, has
/// trust `host`.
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
    /// `host` for a step the daemon saw itself, `guestRoot` for one the guest reported.
    public var trust: Trust = .host

    /// A step. A `url` over `maxURLBytes` is shortened and marked, so a navigation
    /// to a long URL is never lost from the trace. A `detail` that could hold typed text is
    /// dropped (`sanitizedDetail`).
    public init(
        actor: Actor, method: String, target: String? = nil, url: String? = nil,
        detail: String? = nil
    ) {
        self.actor = actor
        self.method = method
        self.target = target
        // An empty url or detail is no value: the guest's wire sends "" for none.
        self.url = url.flatMap { $0.isEmpty ? nil : Self.shortenedURL($0) }
        self.detail = detail.flatMap {
            let kept = Self.sanitizedDetail(method: method, detail: $0)
            return kept.isEmpty ? nil : kept
        }
    }

    /// The end of a URL that was shortened to fit `maxURLBytes`.
    public static let shortenedMarker = "...[shortened]"

    /// `url` as it is, or, over `maxURLBytes`, its start (cut between characters) followed by
    /// `shortenedMarker`, `maxURLBytes` at most in all.
    public static func shortenedURL(_ url: String) -> String {
        guard url.utf8.count > maxURLBytes else { return url }
        let room = maxURLBytes - shortenedMarker.utf8.count
        var kept = String.UnicodeScalarView()
        var bytes = 0
        for scalar in url.unicodeScalars {
            let size = String(scalar).utf8.count
            guard bytes + size <= room else { break }
            kept.append(scalar)
            bytes += size
        }
        return String(kept) + shortenedMarker
    }

    /// The only details a step of an `Input.*` method may carry: named keys that type nothing. The guest side has the same list (`BrowserKeyDetails` in Go).
    public static let keyDetails: Set<String> = [
        "Enter", "Tab", "Backspace", "Delete", "Escape", "Insert",
        "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
        "Home", "End", "PageUp", "PageDown",
        "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12",
    ]

    /// The detail of a guest's step that claimed to be the person's. It is
    /// a fixed text, so every method may carry it.
    public static let claimedPerson = "claimed person"

    /// `detail` as a step of `method` may carry it: for an `Input.*` method only a name of
    /// `keyDetails`, for `DOM.setFileInputFiles` nothing; anything else becomes empty.
    public static func sanitizedDetail(method: String, detail: String) -> String {
        if detail == claimedPerson { return detail }
        if method == "DOM.setFileInputFiles" { return "" }
        if method.hasPrefix("Input."), !keyDetails.contains(detail) { return "" }
        return detail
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
        guard trust == .host || (trust == .guestRoot && actor == .agent) else {
            return "the trust does not fit the actor"
        }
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
            runId: runId, id: 0, ts: ts, kind: .browser, source: Self.source, trust: trust,
            summary: summary, status: .ok, attrs: .object(attrs))
    }

    /// Reads a `browser` event strictly: the kind and source of the host, trust `host`, or
    /// `guest-root` with actor `agent`, no blobs, no parent and no tool id, exactly the allowed
    /// keys, and the fixed summary. Anything else, such as an extra text field, gives nil.
    public init?(event: Event) {
        guard event.kind == .browser, event.source == Self.source,
            event.blobs == nil, event.toolUseId == nil, event.parentId == nil,
            event.status == .ok, case .object(let attrs)? = event.attrs,
            Set(attrs.keys).isSubset(of: Key.all),
            case .string(let actorText)? = attrs[Key.actor], let actor = Actor(rawValue: actorText),
            var step = BrowserStep(actor: actor, attributes: attrs)
        else { return nil }
        step.trust = event.trust
        guard step.violation == nil, event.summary == step.summary,
            // A stored step is read as it is: nothing shortened or dropped on the way.
            attrs[Key.url] == step.url.map(RecordJSON.string),
            attrs[Key.detail] == step.detail.map(RecordJSON.string)
        else { return nil }
        self = step
    }
}
