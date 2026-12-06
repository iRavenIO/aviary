import AviaryKit
import Foundation
import Observation

/// The Credentials tab of Settings (C64, points 9 and 22): one collapsible group per catalog
/// agent, each with its own `CredentialsModel`. The group of an agent with no way a run can take
/// starts open; a connected agent's group starts closed. The open state is decided once, after
/// the first `refresh`, so a group does not jump while the person works in it.
@MainActor @Observable
public final class CredentialsGroups {
    /// One agent's group.
    public struct Group: Identifiable {
        public var id: String { agent.id }
        public let agent: SetupAgent
        public let model: CredentialsModel
    }

    /// The groups, in catalog order. Never empty: a catalog that cannot be read gives the
    /// default agent's group.
    public let groups: [Group]
    /// The ids of the open groups.
    public private(set) var openIds: Set<String> = []
    /// True once the open state was decided.
    public private(set) var settled = false

    /// - Parameters:
    ///   - client: the credential calls, or nil when the app has no daemon to ask.
    ///   - agents: the catalog; the built-in definitions by default.
    public init(
        client: (any CredentialsClient)?, agents: [SetupAgent] = SetupModel.builtInAgents()
    ) {
        let listed = agents.isEmpty ? SetupModel.fallbackAgents : agents
        groups = listed.map {
            Group(agent: $0, model: CredentialsModel(client: client, agentId: $0.id))
        }
    }

    /// The group of `agentId`, or nil.
    public func group(_ agentId: String) -> Group? { groups.first { $0.id == agentId } }

    public func isOpen(_ agentId: String) -> Bool { openIds.contains(agentId) }

    /// Opens or closes a group.
    public func setOpen(_ agentId: String, _ open: Bool) {
        guard group(agentId) != nil else { return }
        if open { openIds.insert(agentId) } else { openIds.remove(agentId) }
    }

    /// Asks the daemon for every agent's ways, then decides the open state the first time.
    public func refresh() async {
        for group in groups { await group.model.refresh() }
        if !settled {
            openIds = Self.startOpen(groups.map { ($0.id, $0.model.isConnected) })
            settled = true
        }
    }

    /// The groups that start open: every agent that is not connected.
    nonisolated static func startOpen(_ agents: [(id: String, connected: Bool)]) -> Set<String> {
        Set(agents.filter { !$0.connected }.map(\.id))
    }
}
