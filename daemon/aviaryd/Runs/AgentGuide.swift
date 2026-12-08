import Foundation

// The guide Aviary gives Claude Code at start (amendment C74; owner's request, 6 December 2026,
// `docs/plans/model-usage-plan.md`, points 4 to 7).
//
// Every run gets a short note on where it runs and the habits that cut tokens without lowering
// the quality of the work (amendment C77: the habits no longer wait for Auto). Since amendment
// C81 the agent chooses each subagent's model and effort by its task; Aviary forces none. The
// text goes into Claude Code's managed memory (`RunMemoryCopy.claudeManagedMemoryPath`), so it is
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

    /// The habits that cut tokens. Every run gets them (amendment C77).
    public static let autoHabits = """
        # Good work with fewer tokens

        The person wants work of full quality at the lowest token cost. Save tokens only where \
        it costs no quality:
        - Give side work to a subagent with a narrow brief, so its context stays small. Ask \
        each for a short summary.
        - Send long command output to a file, then read only the lines you need (grep, or \
        Read with an offset and a limit).
        - Read only the part of a file you need, and do not read a file again unless it changed.
        - Be specific: open the files the task names before searching widely.
        - Keep replies short. Spend effort on hard design and security questions, not on \
        routine steps.

        """

    /// How to choose each subagent's model and effort (amendment C81). Every run gets it.
    public static let subagentChoice = """
        # Choose the model and effort of each subagent

        Aviary sets no subagent model. Choose one on every Agent call, by the task:
        - haiku: searching, reading files or logs, running tests, small edits.
        - sonnet: writing and fixing code, routine reviews.
        - opus: architecture, design, technical or security review, hard bugs.
        - fable, when your model list has it: only a narrow question opus could not settle.
        Set the effort the same way when the tool takes one: low for routine work, high for \
        design and review. If your own model does not fit the task, tell the person: they can \
        change the model, effort and context size in Aviary's session panel.

        """

    /// The guide of a run of `agentId`; nil for another agent. `auto` (the run's model was
    /// picked by Auto) no longer changes the text (amendment C77); it is kept for the callers.
    public static func text(agentId: String, auto: Bool) -> String? {
        guard agentId == Self.agentId else { return nil }
        return sandboxNote + "\n" + autoHabits + "\n" + subagentChoice
    }
}
