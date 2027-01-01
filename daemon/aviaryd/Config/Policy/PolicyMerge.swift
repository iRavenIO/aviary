import AviaryKit
import Foundation

/// One of the policies that hold for a run at the same time (ADR 0014).
public struct PolicyLayer: Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        /// A policy that was read, with the SHA-384 of its bytes and what its reading warned of.
        case read(PolicyDocument, sha384: String, warnings: [Diagnostic])
        /// The place could not say what its policy is. The merge refuses.
        case unreadable
        /// The place has no policy, so the layer takes no part.
        case none
    }

    /// Where the policy comes from, in the words of the program; a refusal names it.
    public let source: String
    public let content: Content
    /// True for a policy that the client of the run sent.
    public let sent: Bool

    public init(source: String, content: Content, sent: Bool = false) {
        self.source = source
        self.content = content
        self.sent = sent
    }

    /// The layer of a place that read its own file.
    public init(source: String, state: PolicyState, sent: Bool = false) {
        switch state {
        case .none: self.init(source: source, content: .none, sent: sent)
        case .invalid, .refused: self.init(source: source, content: .unreadable, sent: sent)
        case .active(let active):
            self.init(
                source: source,
                content: .read(
                    active.document, sha384: active.sha384, warnings: active.notices),
                sent: sent)
        }
    }
}

/// A document that took part in a merge. The log of a run names each.
public struct PolicyLayerName: Sendable, Equatable {
    public let source: String
    public let id: String
    public let version: Int
    public let sha384: String

    public var text: String { "\(source) (policy \(id), version \(version))" }
}

/// Several policies made one.
public struct MergedPolicy: Sendable, Equatable {
    /// The policy for the fold and the gate; nil when no layer has one.
    public let document: PolicyDocument?
    /// The documents that took part, strongest first.
    public let layers: [PolicyLayerName]
    /// The presets that did not hold; for one layer, what its reading warned of.
    public let warnings: [Diagnostic]
    /// The keys on which the policies disagreed and which hold their strictest value for it
    /// (ADR 0020). For the person, who sees a closed key that no single policy closes.
    public var closed: [PolicyMergeRefusal.Conflict] = []
}

/// Why no run can start under the policies together. Nothing was chosen between them.
public enum PolicyMergeRefusal: Error, Sendable, Equatable {
    /// A layer's policy could not be read.
    case unreadable(source: String)
    case conflicts([Conflict])

    public struct Conflict: Sendable, Equatable {
        /// The key; empty when the documents themselves are in conflict, `allow["…"]` for two
        /// limits.
        public let key: String
        public let first: PolicyLayerName
        public let second: PolicyLayerName
        public let reason: String
    }

    public var message: String {
        switch self {
        case .unreadable(let source): return "the policy of \(source) cannot be read"
        case .conflicts(let found):
            let most = 8
            var parts = found.prefix(most).map { conflict in
                "\(conflict.key.isEmpty ? "" : conflict.key + ": ")\(conflict.reason), between "
                    + "\(conflict.first.text) and \(conflict.second.text)"
            }
            if found.count > most { parts.append("and \(found.count - most) more") }
            return "the policies cannot hold together; " + parts.joined(separator: "; ")
        }
    }
}

/// Makes one policy of several by ADR 0014: between two policies the stricter value holds, and
/// what cannot be compared refuses. It gives the answers of `MergeLayers` in `go/policy`.
public enum PolicyMerge {
    /// The file the values of a merged policy are marked with.
    static let file = "<merged policy>"

    struct Taken {
        let document: PolicyDocument
        var name: PolicyLayerName
        var sent: Bool
        let warnings: [Diagnostic]
    }

    /// `layers` come with the strongest first. With `closesKeys` a conflict between forced values
    /// closes the one key in place of refusing the run, when the key has one strictest value and every
    /// limit allows it (ADR 0020).
    public static func merge(_ layers: [PolicyLayer], closesKeys: Bool = false)
        throws(PolicyMergeRefusal) -> MergedPolicy
    {
        let kept = try distinct(layers)
        let names = kept.map(\.name)
        guard let first = kept.first else {
            return MergedPolicy(document: nil, layers: [], warnings: [])
        }
        if kept.count == 1 {
            return MergedPolicy(document: first.document, layers: names, warnings: first.warnings)
        }
        var merger = PolicyMerger(layers: kept, closesKeys: closesKeys)
        let force = merger.force()
        let allow = merger.limits()
        let (defaults, leftOut) = merger.presets(allow)
        if !merger.conflicts.isEmpty { throw .conflicts(merger.conflicts) }
        var document = PolicyDocument(
            id: names.map(\.id).joined(separator: ", "), version: PolicyDocument.mergedVersion,
            file: file, force: force, defaults: defaults, allow: allow)
        document.parts = kept.map(\.document)
        document.leftOut = leftOut
        return MergedPolicy(
            document: document, layers: names, warnings: merger.warnings, closed: merger.closed)
    }

    /// Leaves out the layers without a policy, the ones that came twice and the older versions.
    static func distinct(_ layers: [PolicyLayer]) throws(PolicyMergeRefusal) -> [Taken] {
        var all: [Taken] = []
        for layer in layers {
            switch layer.content {
            case .none: continue
            case .unreadable: throw .unreadable(source: layer.source)
            case .read(let document, let sha384, let warnings):
                if document.isClosed { throw .unreadable(source: layer.source) }
                let name = PolicyLayerName(
                    source: layer.source, id: document.id, version: document.version,
                    sha384: sha384)
                all.append(
                    Taken(document: document, name: name, sent: layer.sent, warnings: warnings))
            }
        }
        var gone = [Bool](repeating: false, count: all.count)
        var conflicts: [PolicyMergeRefusal.Conflict] = []
        for i in all.indices {
            let a = all[i]
            for j in 0..<i {
                let b = all[j]
                if gone[i] || gone[j] || a.name.id != b.name.id { continue }
                if a.name.sha384 == b.name.sha384 {
                    gone[i] = true
                    all[j].sent = a.sent && b.sent
                } else if a.name.version == b.name.version {
                    conflicts.append(
                        .init(
                            key: "", first: b.name, second: a.name,
                            reason: "two documents have the same id and version and other bytes"))
                } else if a.name.version < b.name.version && (!b.sent || a.sent) {
                    // A document the client sent never puts away one of the place (rule 3).
                    gone[i] = true
                } else if a.name.version > b.name.version && (!a.sent || b.sent) {
                    gone[j] = true
                }
            }
        }
        if !conflicts.isEmpty { throw .conflicts(conflicts) }
        return all.indices.filter { !gone[$0] }.map { all[$0] }
    }
}
