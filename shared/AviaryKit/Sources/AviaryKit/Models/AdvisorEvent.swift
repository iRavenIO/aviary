import Foundation

/// One step of a suggestion as an `advisor` event (amendment C45, plan `context-plan.md`
/// section 10 E). Source `host.vm` (the daemon's own host events, as `lifecycle`), trust
/// `host`. It carries names and numbers only: no task text, no answer text, no free text.
public struct AdvisorStep: Sendable, Equatable {
    /// The keys of the event's `attrs`, and no others.
    public enum Key {
        public static let domain = "domain"
        public static let provider = "provider"
        public static let modelVersion = "modelVersion"
        public static let inputBytes = "inputBytes"
        public static let durationMs = "durationMs"
        public static let suggestionId = "suggestionId"
        public static let result = "result"
        /// The model picked at start (domain `model`, amendment C69). Protocol 32.
        public static let model = "model"
        /// Why that model was picked (`ModelPickReason`). Protocol 32.
        public static let reason = "reason"

        public static let all: Set<String> = [
            domain, provider, modelVersion, inputBytes, durationMs, suggestionId, result, model,
            reason,
        ]
    }

    /// The longest `modelVersion`, in bytes.
    public static let maxModelVersionBytes = 64
    /// The source every `advisor` event has.
    public static let source = EventSource.hostVM

    public var domain: AdviceDomain
    public var provider: AdviceProvider
    /// The local model's version; always nil for `rules`.
    public var modelVersion: String?
    public var inputBytes: Int64
    public var durationMs: Int64
    public var suggestionId: SuggestionID
    public var result: AdviceResult
    /// The model picked at start, one of the definition's models. Set exactly for domain
    /// `model`; it is a model name of the closed form of `isValidModelName`, never task text.
    public var model: String?
    /// Why `model` was picked. Set exactly for domain `model`.
    public var reason: ModelPickReason?

    public init(
        domain: AdviceDomain, provider: AdviceProvider = .rules, modelVersion: String? = nil,
        inputBytes: Int64 = 0, durationMs: Int64 = 0, suggestionId: SuggestionID,
        result: AdviceResult, model: String? = nil, reason: ModelPickReason? = nil
    ) {
        self.model = model
        self.reason = reason
        self.domain = domain
        self.provider = provider
        self.modelVersion = modelVersion
        self.inputBytes = inputBytes
        self.durationMs = durationMs
        self.suggestionId = suggestionId
        self.result = result
    }

    /// The fixed summary of a step, made from the closed names only.
    public var summary: String {
        "Advice \(suggestionId.rawValue) \(result.rawValue)"
    }

    /// Nil when the step keeps every bound; else the rule it breaks.
    public var violation: String? {
        guard suggestionId.domain == domain else { return "the suggestion is of another domain" }
        guard inputBytes >= 0, durationMs >= 0 else { return "a number is out of range" }
        if domain == .model {
            guard let model, Self.isValidModelName(model), reason != nil else {
                return "a model step names no valid model or no reason"
            }
        } else {
            guard model == nil, reason == nil else { return "only a model step names a model" }
        }
        switch provider {
        case .rules:
            guard modelVersion == nil else { return "rules have no model version" }
        case .localModel:
            guard let version = modelVersion, Self.isValidModelVersion(version) else {
                return "the model version is not in the allowed form"
            }
        }
        return nil
    }

    /// 1 to `maxModelVersionBytes` bytes of ASCII letters, digits, `.`, `-` and `_`.
    public static func isValidModelVersion(_ text: String) -> Bool {
        let bytes = text.utf8
        return !bytes.isEmpty && bytes.count <= maxModelVersionBytes
            && bytes.allSatisfy {
                ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A)
                    || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2E || $0 == 0x2D || $0 == 0x5F
            }
    }

    /// 1 to 64 ASCII letters, digits, `.`, `-`, `_`, `[` or `]`, not starting with `-`: the
    /// form of a model name the daemon passes (amendment C33), so no text of a task fits.
    public static func isValidModelName(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard (1...64).contains(bytes.count), bytes[0] != 0x2D else { return false }
        return bytes.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == 0x2E || $0 == 0x2D || $0 == 0x5F || $0 == 0x5B || $0 == 0x5D
        }
    }

    /// The event of this step for run `runId` at `ts`, or nil when the step breaks a bound.
    public func event(runId: RunID, at ts: EpochMicroseconds) -> Event? {
        guard violation == nil else { return nil }
        var attrs: [String: RecordJSON] = [
            Key.domain: .string(domain.rawValue), Key.provider: .string(provider.rawValue),
            Key.inputBytes: .int(inputBytes), Key.durationMs: .int(durationMs),
            Key.suggestionId: .string(suggestionId.rawValue), Key.result: .string(result.rawValue),
        ]
        if let modelVersion { attrs[Key.modelVersion] = .string(modelVersion) }
        if let model { attrs[Key.model] = .string(model) }
        if let reason { attrs[Key.reason] = .string(reason.rawValue) }
        return Event(
            runId: runId, id: 0, ts: ts, kind: .advisor, source: Self.source, trust: .host,
            summary: summary, status: .ok, attrs: .object(attrs))
    }

    /// Reads an `advisor` event strictly: the kind, source and trust of the host, no blobs, no
    /// parent and no tool id, exactly the allowed keys with values of the closed lists, and the
    /// fixed summary. Anything else, such as an extra text field, gives nil.
    public init?(event: Event) {
        guard event.kind == .advisor, event.source == Self.source, event.trust == .host,
            event.blobs == nil, event.toolUseId == nil, event.parentId == nil,
            event.status == .ok, case .object(let attrs)? = event.attrs,
            Set(attrs.keys).isSubset(of: Key.all),
            case .string(let domainText)? = attrs[Key.domain],
            let domain = AdviceDomain(rawValue: domainText),
            case .string(let providerText)? = attrs[Key.provider],
            let provider = AdviceProvider(rawValue: providerText),
            case .int(let inputBytes)? = attrs[Key.inputBytes],
            case .int(let durationMs)? = attrs[Key.durationMs],
            case .string(let idText)? = attrs[Key.suggestionId],
            let id = SuggestionID(rawValue: idText),
            case .string(let resultText)? = attrs[Key.result],
            let result = AdviceResult(rawValue: resultText)
        else { return nil }
        var modelVersion: String?
        switch attrs[Key.modelVersion] {
        case nil: break
        case .string(let text)?: modelVersion = text
        default: return nil
        }
        var model: String?
        switch attrs[Key.model] {
        case nil: break
        case .string(let text)?: model = text
        default: return nil
        }
        var reason: ModelPickReason?
        switch attrs[Key.reason] {
        case nil: break
        case .string(let text)?:
            guard let known = ModelPickReason(rawValue: text) else { return nil }
            reason = known
        default: return nil
        }
        let step = AdvisorStep(
            domain: domain, provider: provider, modelVersion: modelVersion,
            inputBytes: inputBytes, durationMs: durationMs, suggestionId: id, result: result,
            model: model, reason: reason)
        guard step.violation == nil, event.summary == step.summary else { return nil }
        self = step
    }
}

/// Why the daemon picked the model of a run with model `auto` at its start (amendment C69).
/// A closed list: the `advisor` event names one of these, never free text.
public enum ModelPickReason: String, Sendable, Codable, CaseIterable {
    /// No earlier run of the project and agent and no task text: the definition's first model.
    case firstListed
    /// The newest earlier run's model finished well, so it is kept.
    case keptFromHistory
    /// The newest earlier run's model did not finish, so the next costlier candidate is used.
    case steppedUp
    /// The newest runs of that model finished with little context, so the next cheaper
    /// candidate is used.
    case steppedDown
    /// The model on this Mac picked it from the task text.
    case chosenFromPrompt
    /// A resumed run keeps the model of the run it continues.
    case keptFromResumedRun
    /// No earlier run: the middle model (Sonnet), not the costliest (amendment C78).
    case middleDefault
    /// The task text asks for design or complex work: the strongest model (amendment C78).
    case designTask
}
