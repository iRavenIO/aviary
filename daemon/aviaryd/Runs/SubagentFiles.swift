import AviaryImages
import AviaryKit
import Foundation

// The subagent definitions Aviary gives a run of an agent that has a place for them
// (the definition's `files.subagents`). They are root-owned
// system files in the agent's managed folder, which has the highest priority, so a project cannot
// shadow them. A definition from that folder loads no project memory, so `builder` and `reviewer`
// carry the guide's two sections in their own body.

/// The six definitions of a run: `reader`, `runner`, `builder`, `reviewer` and the long forms
/// `builder-long` and `reviewer-long`.
public enum SubagentFiles {
    /// The skill `aviary-work`: one more file of the group,
    /// sent with the six definitions or not at all.
    public static let skillName = "aviary-work"

    /// The names, in the order the files are made.
    public static let names = [
        "reader", "runner", "builder", "reviewer", "builder-long", "reviewer-long",
    ]

    /// The six definitions for a run with `facts`, as (path, text) pairs; `path` is the
    /// definition's `files.subagents`.
    public static func files(
        _ facts: AgentGuide.Facts, at path: String
    ) -> [(path: String, text: String)] {
        let sections = AgentGuide.subagentSections(facts)
        return names.map { name in
            let long = name.hasSuffix("-long")
            let base = long ? String(name.dropLast("-long".count)) : name
            return (
                named(path, name),
                definition(
                    name: name, base: base, long: long, sections: sections,
                    saves: facts.savesOutput, gate: facts.hasReadGate)
            )
        }
    }

    /// `path` with `name` in place of `{name}`.
    static func named(_ path: String, _ name: String) -> String {
        path.replacingOccurrences(of: "{name}", with: name)
    }

    /// The six definitions and the skill as system files, mode 0644: the whole group. Empty for an
    /// agent with no place for both.
    public static func systemFiles(
        _ facts: AgentGuide.Facts, places: AgentDefinition.Files
    ) -> [RunSystemFile] {
        guard let subagents = places.subagents, let skillPath = places.skill else { return [] }
        let skill = skillText(saves: facts.savesOutput, gate: facts.hasReadGate)
        let all = files(facts, at: subagents) + [(named(skillPath, skillName), skill)]
        return all.map { RunSystemFile(path: $0.0, mode: "0644", data: Array($0.1.utf8)) }
    }

    /// The text of the skill. It holds no data of a run.
    public static func skillText(saves: Bool, gate: Bool) -> String {
        let saved = (saves ? savedOutputLine : "") + (gate ? readGateLine : "")
        return """
            ---
            name: aviary-work
            description: How to split a task, brief the subagents, review and test. Read it before you start a task that needs more than one change.
            ---

            ## Split

            Understand the task first. Cut it into tasks of one purpose and about five files.
            Put them in order. Run one writer at a time.

            ## Brief

            Give each `builder` a brief like this:

            ```
            Goal: what the change does, in one sentence.
            Files and lines: the paths and line ranges to read and edit.
            Build: what to add or change.
            Do not touch: files and behavior that stay as they are.
            Run: the exact command that proves it, with its log file.
            Report: files changed, command results, what is left, doubts. At most 200 words.
            ```

            ## Read and run

            Ask `reader` about files and logs. Name the files and put the question in the brief.
            Ask `runner` for tests and long commands. Send the output to a file and ask only for
            the status line, the counts and the failures.\(saved)

            ## Review

            After the last task of a feature, call `reviewer` once over the whole feature.
            Send its faults to the same `builder` with `SendMessage`. Then send the same reviewer
            the list of faults with `SendMessage` and ask it to check only that they are fixed and
            that the fixes added no new fault.

            ## Test

            Run only the tests of what changed. Run a failed test again alone. If it fails twice,
            it is a fault: fix it. If it passes, it is flaky: fix the test yourself.

            ## Order and cache

            Send consecutive tasks to the same subagent without long gaps. Run long checks
            together at the end, in the background. Use `builder-long` or `reviewer-long` only
            when you need the same subagent again after 5 to 60 minutes.

            """
    }

    /// The skill's sentences on the saved output and the refused read; only with the hook set.
    private static let savedOutputLine =
        " A long output of a command that succeeds is saved to a file by itself; a command that may"
        + " fail you send to a file yourself (`cmd > file 2>&1`), then grep it."
    private static let readGateLine =
        " Only `reader` may read a long file whole. The main agent reads a range or asks `reader`."

    private struct Spec {
        var description: String
        var model: String
        var effort: String
        var tools: String
    }

    private static func spec(_ base: String) -> Spec {
        switch base {
        case "reader":
            return Spec(
                description:
                    "Reads files, logs and command output and answers a question about them in a few lines.",
                model: "haiku", effort: "low", tools: "Read, Grep, Glob, Write")
        case "runner":
            return Spec(
                description:
                    "Runs tests, builds and other long commands and reports only the result and the failures.",
                model: "haiku", effort: "low", tools: "Bash, Read, Grep, Glob, Write")
        case "builder":
            return Spec(
                description:
                    "Makes one small change to the project from a brief that names the goal, the files and the limits.",
                model: "sonnet", effort: "medium", tools: "Read, Edit, Write, Grep, Glob, Bash")
        default:
            return Spec(
                description:
                    "Reviews finished work once and reports the faults; it changes no project file.",
                model: "opus", effort: "medium", tools: "Read, Grep, Glob, Bash")
        }
    }

    private static func definition(
        name: String, base: String, long: Bool, sections: String, saves: Bool, gate: Bool
    )
        -> String
    {
        let spec = spec(base)
        var head = [
            "---",
            "name: \(name)",
            "description: \(spec.description)",
            "model: \(spec.model)",
            "effort: \(spec.effort)",
            "tools: \(spec.tools)",
        ]
        if long {
            head += ["experimental:", "  cacheTtl: 1h"]
        }
        head += ["---", ""]
        return head.joined(separator: "\n")
            + body(base, sections: sections, saves: saves, gate: gate)
    }

    private static let reportRule = [
        "Report in at most 200 words. Put details in a file and return its path.",
        "Long output goes to a file in the system temp folder (`/tmp`), never into your answer.",
    ]

    private static func body(_ base: String, sections: String, saves: Bool, gate: Bool) -> String {
        var lines: [String]
        switch base {
        case "reader":
            lines = [
                "You read files, logs and command output and answer the question you were given.",
                "Read only what the question needs. Do not change any project file. You may write a",
                "file only to hold long output.",
                "Answer in at most 15 lines. Name each finding with its file and line.",
                "Write long output to a file and return its path.",
            ]
            if gate {
                lines.append(
                    "You may read whole files; the main agent cannot read a long file whole.")
            }
        case "runner":
            lines = [
                "You run the commands you were given, such as tests and builds, and report the result.",
                "Change nothing except the output files you write. Do not edit project files.",
                "Send each command's output to a file. Report the status line, the counts, each",
                "failure, and the last 40 lines of the output.",
                "Write long output to a file and return its path.",
            ]
            if saves {
                lines += [
                    "A long output of a command that succeeds is saved by itself; the result gives its",
                    "path. A command that may fail, such as a test, you send to a file yourself",
                    "(`cmd > file 2>&1`). Search that file",
                    "with grep for the failures; report the path, the status line, the counts and the",
                    "failing lines.",
                ]
            }
        case "builder":
            lines = [
                "You make the change the brief describes and nothing more. Read only the files and",
                "lines the brief names, and edit only the files it lists. If the task cannot be done",
                "as written, do the rest and say what is blocked.",
                "Run the tests of what you changed and report their result.",
                "",
                "Where you run: inside the VM of this run. The sections below tell what you may do,",
                "where the files are, how to ask and what to do about secrets.",
                "",
                sections,
                "",
                "Report: files changed, commands run with their result, what you did not do, and any",
                "doubt. At most 200 words; details go in a file whose path you return.",
                "Long output goes to a file in the system temp folder (`/tmp`).",
            ]
            return lines.joined(separator: "\n") + "\n"
        default:
            lines = [
                "You review the finished work once and report its faults. Change no project file.",
                "Check the work against its brief: correctness, edge cases, security, tests that",
                "would catch a fault. Run commands only to read or to test.",
                "If you are asked to check fixes, check only that the faults are fixed and that the",
                "fixes added no new fault.",
                "",
                "Where you run: inside the VM of this run. The sections below tell what you may do,",
                "where the files are, how to ask and what to do about secrets.",
                "",
                sections,
                "",
                "Report: the report is your whole answer, at most 300 words. List every fault with",
                "its file and line and why it is a fault, the most serious first, or say \"none\".",
            ]
            return lines.joined(separator: "\n") + "\n"
        }
        lines += reportRule
        return lines.joined(separator: "\n") + "\n"
    }
}
