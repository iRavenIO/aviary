import ArgumentParser
import AviaryKit
import Foundation

/// The CLI reference (ruling L4): every command's help, as `--help` prints it, in one Markdown
/// text. It walks the command tree and asks the parser for each command's help, so no help text
/// has a second copy. The width is fixed and nothing in it changes per build or per terminal.
enum CLIReference {
    /// The width the help is wrapped at, so the text does not depend on the terminal.
    static let columns = 100

    /// One command of the tree: its words after `aviary` and its type.
    struct Entry {
        var path: [String]
        var command: any ParsableCommand.Type

        /// `aviary`, `aviary config`, `aviary config show`.
        var title: String { (["aviary"] + path).joined(separator: " ") }
    }

    /// Every command below `root`, `root` first, depth first in the order of `subcommands`.
    static func entries(
        from root: any ParsableCommand.Type = AviaryCommand.self, path: [String] = []
    ) -> [Entry] {
        var found = [Entry(path: path, command: root)]
        for sub in root.configuration.subcommands where sub.configuration.shouldDisplay {
            let name = sub._commandName
            found += entries(from: sub, path: path + [name])
        }
        return found
    }

    /// The entries of the command `words` names and of every command below it, or nil when no
    /// command has that name.
    static func entries(named words: [String]) -> [Entry]? {
        let all = entries()
        guard all.contains(where: { $0.path == words }) else { return nil }
        return all.filter { $0.path.starts(with: words) }
    }

    /// The help of one command, as `--help` prints it at `columns`, without trailing spaces.
    static func help(_ entry: Entry) -> String {
        let text =
            entry.path.isEmpty
            ? AviaryCommand.helpMessage(columns: columns)
            : AviaryCommand.helpMessage(for: entry.command, columns: columns)
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                var line = Substring(line)
                while line.last == " " { line = line.dropLast() }
                return String(line)
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
    }

    /// The Markdown text of `entries`.
    static func text(_ entries: [Entry]) -> String {
        var parts = [
            "# Aviary command reference",
            "This file is made by `make cli-reference` from the help of the `aviary` command "
                + "(`aviary reference`). Do not edit it by hand. `aviary <command> --help` prints "
                + "the same text for one command.",
        ]
        for entry in entries {
            parts.append("## " + entry.title)
            parts.append("```text\n" + help(entry) + "\n```")
        }
        return parts.joined(separator: "\n\n")
    }

    /// The whole reference.
    static var text: String { text(entries()) }
}

/// `aviary reference [<command>...]` (ruling L4).
struct ReferenceCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "reference",
        abstract: "Print the reference of every command, or of one, as Markdown.",
        discussion: """
            The reference holds each command's usage, its help and every option, the same \
            text as --help. `make cli-reference` writes it to docs/cli-reference.md.
            """)

    @Argument(
        help: ArgumentHelp(
            "The command, such as run or config show. It prints that command and the commands "
                + "below it. Default: every command.",
            valueName: "command"))
    var command: [String] = []

    func perform(in context: CLIContext) async -> Int32 {
        guard let entries = CLIReference.entries(named: command) else {
            context.printError(
                "aviary: there is no command \""
                    + SafeText.clean(command.joined(separator: " "), keepNewlines: false)
                    + "\". `aviary --help` lists the commands.")
            return ExitStatus.usage
        }
        context.print(CLIReference.text(entries))
        return ExitStatus.valid
    }
}
