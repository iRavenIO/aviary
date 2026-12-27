import AviaryConfig
import AviaryKit
import Foundation

// The sign-in way of a run. Each way of an agent's credential has
// its own slot, `<slot>-<way id>`. The old slot, the bare name, still counts for the way whose
// header and format it has while that way's own slot has no record. Nothing is moved or
// deleted. The rule's credential name stays the bare name; the start maps it to the slot of
// the run's way. Everything here is pure: the caller reads the secret of the slot it returns.

public enum RunSignIn {
    /// What the store holds for one slot, without its secret.
    public struct Stored: Sendable, Equatable {
        /// The header, nil for a slot that is not a header slot (basic auth).
        public var header: String?
        public var format: String?
        public var hosts: [String]

        public init(header: String?, format: String?, hosts: [String]) {
            self.header = header?.lowercased()
            self.format = format
            self.hosts = hosts
        }
    }

    /// The slot to read and the way it is read for.
    public struct Pick: Sendable, Equatable {
        public var slot: String
        public var choice: RunAgentCredential.Choice

        public init(slot: String, choice: RunAgentCredential.Choice) {
            self.slot = slot
            self.choice = choice
        }
    }

    /// The slot of a way: `<slot>-<way id>`, for example `anthropic-subscription`.
    public static func slot(of credential: RunAgentCredential, way: String) -> String {
        "\(credential.slot)-\(way)"
    }

    /// Every way id of the agent's credentials, in the definition's order, each once.
    public static func wayIds(_ credentials: [RunAgentCredential]) -> [String] {
        var seen = Set<String>()
        return credentials.flatMap { $0.choices.map(\.id) }.filter { seen.insert($0).inserted }
    }

    /// Refuses a `run.agent.signIn` that is not a way id of the agent's definition, and any
    /// value for an agent without a credentials block. The message lists the ids and never
    /// quotes the value.
    public static func check(
        _ value: String?, credentials: [RunAgentCredential], policy: ActivePolicy? = nil
    ) throws(AviaryError) {
        guard let value else { return }
        let ids = wayIds(credentials)
        guard !ids.isEmpty else {
            throw AviaryError(
                .configInvalid,
                message: "run.agent.signIn is set, but the run's agent has no sign-in ways. "
                    + "Remove run.agent.signIn.")
        }
        guard ids.contains(value) else {
            throw AviaryError(
                .configInvalid,
                message: "run.agent.signIn must be one of the agent's sign-in ways: "
                    + ids.joined(separator: ", ") + ".")
        }
        // A way outside the policy's `allow` is refused, with the policy named.
        if let policy,
            !PolicyDocument.offeredWays(ids, under: policy.document).contains(value)
        {
            let allowed = PolicyDocument.offeredWays(ids, under: policy.document)
            throw AviaryError(
                .configInvalid,
                message: "The policy \(policy.document.id) does not allow this sign-in way. "
                    + "Allowed: " + (allowed.isEmpty ? "none" : allowed.joined(separator: ", "))
                    + ".")
        }
    }

    /// The slot to read for `credential`, the slot of a rule's credential name, and the way it
    /// is read for.
    ///
    /// - `wanted`: the run's way id, or nil to pick (the only way with a stored
    ///   credential, else the first in the definition's order).
    /// - `stored`: what the store holds for a slot name, nil when it holds no record with a
    ///   secret. It never reads a secret.
    ///
    /// Refuses with `credentialMissing` when the way has no credential, and with
    /// `configInvalid` when the way's own slot has a header or format the way does not name,
    /// or hosts outside the definition's hosts for the slot.
    public static func pick(
        _ credential: RunAgentCredential, wanted: String?, stored: (String) -> Stored?
    ) throws(AviaryError) -> Pick {
        let old = stored(credential.slot)
        let oldOwner = Self.oldOwner(credential, old: old, stored: stored)

        /// The slot that holds the way's credential and its record, nil when none does.
        func found(_ choice: RunAgentCredential.Choice) -> (slot: String, record: Stored)? {
            let own = slot(of: credential, way: choice.id)
            if let record = stored(own) { return (own, record) }
            if oldOwner == choice.id, let old { return (credential.slot, old) }
            return nil
        }

        let choice: RunAgentCredential.Choice
        let holder: (slot: String, record: Stored)
        if let wanted {
            guard let named = credential.choices.first(where: { $0.id == wanted }) else {
                throw AviaryError(
                    .configInvalid,
                    message: "run.agent.signIn must be one of the sign-in ways of credential "
                        + "\(credential.slot): "
                        + credential.choices.map(\.id).joined(separator: ", ") + ".")
            }
            guard let held = found(named) else {
                throw AviaryError(
                    .credentialMissing,
                    message: "The run's sign-in way \(named.id) (\(named.title)) has no "
                        + "credential. Store one with `aviary sign-in --way \(named.id)` or in "
                        + "Settings.")
            }
            choice = named
            holder = held
        } else {
            // The only way with a credential; with several, the first in the
            // definition's order.
            var first: (RunAgentCredential.Choice, (slot: String, record: Stored))?
            for way in credential.choices {
                if let held = found(way) {
                    first = (way, held)
                    break
                }
            }
            guard let first else {
                throw AviaryError(
                    .credentialMissing,
                    message: "The credential slot \(credential.slot) holds no credential for any "
                        + "sign-in way, and the run's rules need it. Store one with "
                        + "`aviary sign-in` or in Settings.")
            }
            choice = first.0
            holder = first.1
        }
        // Never send a secret under a header or format the way does not name.
        guard matches(holder.record, choice) else {
            throw AviaryError(
                .configInvalid,
                message: "The credential slot \(holder.slot) does not have the header and format "
                    + "of the sign-in way \(choice.id), so it is not used. Store it again with "
                    + "`aviary sign-in --way \(choice.id)`.")
        }
        // The slot may name only hosts the definition names for this credential.
        guard holder.record.hosts.allSatisfy({ credential.hosts.contains($0) }) else {
            throw AviaryError(
                .configInvalid,
                message: "The credential slot \(holder.slot) lists a host the agent's definition "
                    + "does not name for \(credential.slot), so it is not used.")
        }
        return Pick(slot: holder.slot, choice: choice)
    }

    /// The id of the way the old (bare) slot counts for: the first whose header and format the
    /// old record has, while that way's own slot holds no record. Nil when none.
    static func oldOwner(
        _ credential: RunAgentCredential, old: Stored?, stored: (String) -> Stored?
    ) -> String? {
        old.flatMap { record in
            // A link way never takes the old slot: its own slot holds only the
            // marker that the way is chosen.
            credential.choices.first { !$0.isLink && matches(record, $0) }
        }.flatMap { choice in
            stored(slot(of: credential, way: choice.id)) == nil ? choice.id : nil
        }
    }

    /// Whether a way's credential is held, and where.
    public enum WayState: Sendable, Equatable {
        /// The way's own slot has a secret.
        case stored
        /// The bare slot counts for this way.
        case storedInOldSlot
        case empty
    }

    /// One way of the agent with its state.
    public struct Listed: Sendable, Equatable {
        public var credential: RunAgentCredential
        public var choice: RunAgentCredential.Choice
        public var state: WayState
    }

    /// Every way of every credential, in the definition's order, with its state, and the way a
    /// run takes with no value set, nil when none holds a secret or `pick` refuses.
    /// Reads no secret: `stored` is what the store holds without one.
    public static func ways(
        _ credentials: [RunAgentCredential], stored: (String) -> Stored?
    ) -> (ways: [Listed], current: String?) {
        var listed: [Listed] = []
        for credential in credentials {
            let owner = oldOwner(
                credential, old: stored(credential.slot), stored: stored)
            for choice in credential.choices {
                let state: WayState
                if stored(slot(of: credential, way: choice.id)) != nil {
                    state = .stored
                } else if owner == choice.id {
                    state = .storedInOldSlot
                } else {
                    state = .empty
                }
                listed.append(Listed(credential: credential, choice: choice, state: state))
            }
        }
        var current: String?
        if let first = listed.first(where: { $0.state != .empty }),
            let pick = try? pick(first.credential, wanted: nil, stored: stored)
        {
            current = pick.choice.id
        }
        return (listed, current)
    }

    private static func matches(_ record: Stored, _ choice: RunAgentCredential.Choice) -> Bool {
        record.header == choice.header && record.format == choice.format
    }
}
