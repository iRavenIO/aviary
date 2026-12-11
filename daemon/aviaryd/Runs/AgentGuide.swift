import Foundation

// The guide Aviary gives Claude Code at start (amendment C74; owner's request, 6 December 2026,
// `docs/plans/model-usage-plan.md`, points 4 to 7).
//
// Every run gets a short note on where it runs. Aviary gives no advice on models, subagents or
// tokens. The text goes into Claude Code's managed memory (`RunMemoryCopy.claudeManagedMemoryPath`), so it is
// read once at start and then cached; no hook prints anything, so no hook costs tokens.

/// The guide's text of a Claude Code run.
public enum AgentGuide {
    /// The only agent that gets the guide: its managed memory is a root-owned file.
    public static let agentId = "claude-code"

    /// The switches that stop Claude Code's side requests in the VM (owner's request,
    /// 7 December 2026): the updater, telemetry, error reports and the install of the official
    /// plugin list. The allow list refuses them anyway; without the switches each start shows
    /// refused rows on the Network page. The person's own configuration can set another value.
    public static let quietEnvironment: [String: String] = [
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL": "1",
    ]

    /// Where the agent runs. Every Claude Code run on Aviary's own image gets it.
    public static let sandboxNote = """
        # Where you run (Aviary)

        You run inside an Aviary sandbox: a Linux VM on the person's Mac.
        - The project folder is shared with the Mac. Other files stay in the VM.
        - All network traffic goes through Aviary's gateway. Only allowed hosts answer; a \
        request to another host fails.
        - When something you need is blocked, say what and why. The person can allow it on \
        Aviary's Network page. Do not try to work around the block.
        - The VM is yours to change: installing packages and tools there is expected. When a \
        download fails because its host is blocked, tell the person the exact host name, so \
        they can allow it (the session panel has one button for the package hosts of common \
        languages, Ubuntu, GitHub and GitLab).
        - Git over SSH has no key here. Use HTTPS remotes.

        """

    /// The guide of a run of `agentId`; nil for another agent. Stage B of the next version
    /// plan replaces the sandbox note.
    public static func text(agentId: String) -> String? {
        guard agentId == Self.agentId else { return nil }
        return sandboxNote
    }
}
