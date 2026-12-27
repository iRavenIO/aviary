import AviaryKit
import Synchronization

// Which policy the checks outside the start of a run meet. A policy
// file that is not valid is never read as "no policy": the last valid one stays in force, and with
// none read since the start every check meets `PolicyDocument.closed`.

/// The last valid policy a loader has read. Copies of a loader share it.
public final class LastPolicy: Sendable {
    private let last = Mutex<(document: PolicyDocument, server: String?)?>(nil)

    init() {}

    /// The policy that counts for `state`. No policy file is no policy, also after a valid one.
    /// `server` names the server's document in force: a policy read without it does not stand in.
    func inForce(_ state: PolicyState, server: String? = nil) -> PolicyDocument? {
        switch state {
        case .none: return nil
        case .active(let active):
            last.withLock { $0 = (active.document, server) }
            return active.document
        case .invalid(let path, _, _):
            let kept = last.withLock { $0 }
            if let kept, kept.server == server { return kept.document }
            return .closed(path)
        case .refused(let path, let message, _):
            var closed = PolicyDocument.closed(path)
            closed.closedReason = message
            return closed
        }
    }
}

extension PolicyDocument {
    /// The stand-in for a policy file that is not valid when no valid one was read before it: every
    /// feature is off, no access request and no choice of a run is allowed, and nothing is saved.
    static func closed(_ path: String) -> PolicyDocument {
        let mark = SourceMark(file: path, line: 1, column: 1)
        func mapping(_ members: [(String, ConfigNode)]) -> ConfigNode {
            ConfigNode(
                .mapping(
                    members.map { ConfigNode.Entry(key: $0.0, keyMark: mark, value: $0.1) }),
                mark: mark)
        }
        let off = PolicyFeature.allCases.map {
            ($0.rawValue, ConfigNode(.bool(false), mark: mark))
        }
        return PolicyDocument(
            id: "", version: 0, file: path, force: mapping([("features", mapping(off))]),
            defaults: mapping([]), allow: [], isClosed: true)
    }

    /// The refusal of a change while the policy file is not valid.
    var closedRefusal: AviaryError {
        if let closedReason {
            return AviaryError(
                .invalidState, message: closedReason + " Nothing was changed.")
        }
        return AviaryError(
            .invalidState,
            message: "The policy file \(file) is not valid, so Aviary cannot tell what it allows. "
                + "Nothing was changed. Fix the file or remove it.")
    }
}
