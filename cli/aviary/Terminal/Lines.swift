import Foundation

/// The lines Aviary writes to the person, drawn for a styled terminal. Plain, every function
/// here gives its text back unchanged, so a pipe, `--plain` and `NO_COLOR` get the bytes they
/// always got.
extension TerminalStyle {
    /// The starts that name the writer of a line in plain output.
    private static let leads = [RunText.prefix, "aviary desktop: ", "aviary: "]

    /// An error: "Error:" in red in place of the lead, then on a second, dim line what to do
    /// now. A text with no lead (a list of names, the parser's usage) is not touched.
    func problem(_ text: String) -> String {
        guard styled else { return text }
        let parserLead = "Error: "
        if text.hasPrefix(parserLead) {
            return paint("Error:", .failure) + " " + text.dropFirst(parserLead.count)
        }
        guard let lead = Self.leads.first(where: text.hasPrefix) else { return text }
        let words = String(text.dropFirst(lead.count))
        return status(.failure, words) + nextLine(NextStep.after(problem: words))
    }

    /// What Aviary says about a run, whole in bright yellow. Never for the output of an agent.
    func note(_ text: String) -> String {
        guard Self.leads.contains(where: text.hasPrefix) else { return text }
        return accent(text)
    }

    /// The sentence of an empty list, and the next command on a second, dim line.
    func empty(_ sentence: String) -> String {
        guard styled else { return sentence }
        return sentence + nextLine(NextStep.after(empty: sentence))
    }

    /// A line of `aviary verify`: "ok" green, "FAILED" and "fault:" red, a warning and a
    /// verdict that proves nothing yellow. The text before the verdict is not judged.
    func verdict(_ line: String) -> String {
        guard styled else { return line }
        for (word, role) in [("fault:", Role.failure), ("warning:", .warning)]
        where line.hasPrefix("  " + word) {
            return "  " + paint(word, role) + line.dropFirst(2 + word.count)
        }
        let start: String.Index
        if let lead = ["Installation log: ", "All: "].first(where: line.hasPrefix) {
            start = line.index(line.startIndex, offsetBy: lead.count)
        } else if line.hasPrefix("Run "), let end = line.range(of: "\": ", options: .backwards) {
            start = end.upperBound
        } else {
            return line
        }
        let words = String(line[start...])
        let head = String(line[..<start])
        for (word, role) in [("FAILED", Role.failure), ("ok", .success)]
        where words.hasPrefix(word) {
            return head + paint(word, role) + words.dropFirst(word.count)
        }
        return head + paint(words, .warning)
    }

    private func nextLine(_ step: String?) -> String { step.map { "\n" + muted($0) } ?? "" }
}

/// What to do after an error or an empty list, in one place. The key is the start of the
/// sentence; a sentence that already says what to do has no entry.
enum NextStep {
    private static let problems: [(start: String, step: String)] = [
        (
            "the Aviary daemon is not available: Aviary is starting",
            "Wait a moment, then run the command again."
        ),
        (
            "the Aviary daemon is not available",
            "Open Aviary from the Applications folder, then run the command again."
        ),
        ("that is not a run id", "See the run ids with: aviary ps"),
        ("that is not a request id", "See the open requests with: aviary access list"),
        ("no open access request has the id", "See the open requests with: aviary access list"),
        ("that is not a golden image id", "See the ids with: aviary image golden list"),
        ("the run failed after", "See what it did with: aviary activity"),
        ("the terminal connection failed", "See if the run goes on with: aviary ps"),
        ("the daemon could not answer", "Run the command again."),
    ]

    private static let start = "Start a run with: aviary run"

    private static let empties: [String: String] = [
        "No active runs.": start,
        "No runs.": start,
        "No events.": "Look further back with: aviary activity --since 7d",
        "No network requests.": "Look further back with: aviary network --since 7d",
        "No finished runs with changes.": "See the active runs with: aviary ps",
        "No containers.": "They show here once the agent has started one.",
        "No open access requests.": "See what the runs did with: aviary activity",
        "No golden images.": "Make one with: aviary image golden new",
        "No agent memory found.": "It shows here after a first run. " + start,
        "No MCP servers found.":
            "Add one to your coding agent on this Mac, then run: aviary mcp list",
        "No memory proposal waits for review.":
            "See the decided ones with: aviary memory proposals --all",
    ]

    /// Every sentence with a step, for the test that each is still written somewhere.
    static var sentences: [String] { problems.map(\.start) + empties.keys.sorted() }

    static func after(problem: String) -> String? {
        problems.first { problem.hasPrefix($0.start) }?.step
    }

    static func after(empty: String) -> String? { empties[empty] }
}

/// The colour of a table cell, from the title of its column. The word stays in the cell, so
/// the colour never says something alone.
enum CellRole {
    private static let good: Set<String> = [
        "running", "ready", "stored", "applied", "enabled", "signed in",
    ]
    private static let waiting: Set<String> = [
        "queued", "starting", "paused", "pending", "open", "partly applied", "building",
        "outdated", "missing", "interrupted", "restarting",
    ]
    private static let bad: Set<String> = ["failed", "build failed", "dead"]
    /// The columns that hold a second fact.
    private static let second: Set<String> = [
        "time", "last", "built", "created", "digest", "size", "accepts", "source",
    ]

    static func of(title: String, cell: String) -> TerminalStyle.Role? {
        let word = cell.trimmingCharacters(in: .whitespaces).lowercased()
        switch title.lowercased() {
        case "state", "secret":
            if good.contains(word) { return .success }
            if waiting.contains(word) { return .warning }
            if bad.contains(word) { return .failure }
            // A container that ended by itself with a status other than 0.
            if word.hasPrefix("exited ("), word != "exited (0)" { return .failure }
            return nil
        case "blocked":
            return (Int(word) ?? 0) > 0 ? .failure : nil
        case let title:
            return second.contains(title) ? .muted : nil
        }
    }
}

extension CLIContext {
    /// One line that says what Aviary did or what the run does now, on standard error.
    func printNote(_ text: String) {
        writeError(style.note(text) + "\n")
    }

    /// One line of `aviary verify`, on standard output.
    func printVerdict(_ line: String) { print(style.verdict(line)) }

    /// The style of a list. A list is not cut to the width here: an id must stay whole.
    var listStyle: TerminalStyle { TerminalStyle(styled: style.styled, width: nil) }
}
