import Foundation

/// One base image the daemon can build (B3). The daemon builds one Linux base definition per
/// agent (`BuildBaseRequest`: `agentId`, and `baseDefinition` nil for the one base of this
/// version), with the agent at the version its definition pins. So the real choice is the agent.
public struct BaseImageChoice: Sendable, Equatable, Identifiable {
    /// The agent id the build request carries.
    public var id: String
    public var title: String
    /// One line: what the image holds.
    public var detail: String
    public var recommended: Bool

    public init(id: String, title: String, detail: String, recommended: Bool) {
        self.id = id
        self.title = title
        self.detail = detail
        self.recommended = recommended
    }

    /// One choice per agent, in the order given. The recommended one is `recommendedId` when it
    /// is listed, else the catalog's default agent, else the first.
    public static func choices(agents: [SetupAgent], recommendedId: String?) -> [BaseImageChoice] {
        let ids = agents.map(\.id)
        let pick =
            recommendedId.flatMap { ids.contains($0) ? $0 : nil }
            ?? (ids.contains(SetupModel.agentId) ? SetupModel.agentId : ids.first)
        return agents.map { agent in
            let pinned = agent.version.map { " \($0)" } ?? ""
            return BaseImageChoice(
                id: agent.id, title: agent.title,
                detail: "Linux with \(agent.title)\(pinned) installed.",
                recommended: agent.id == pick)
        }
    }

    /// The choice selected before the person picks: the recommended one.
    public static func defaultId(_ choices: [BaseImageChoice]) -> String? {
        choices.first { $0.recommended }?.id ?? choices.first?.id
    }
}
