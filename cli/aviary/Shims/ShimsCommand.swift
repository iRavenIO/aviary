import ArgumentParser
import AviaryKit
import Foundation

/// `aviary shims install, check, remove` (spec 12.8, amendments B8 and B19, ruling R16).
struct ShimsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "shims",
        abstract: "Install, check or remove the command shims and the shell startup block.",
        subcommands: [Install.self, Check.self, Remove.self])

    struct Install: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show the exact changes; with --yes, write them.")

        @Option(
            name: .long,
            help: ArgumentHelp(
                "The shell: zsh, bash or fish. Default: the one $SHELL names.",
                valueName: "shell"))
        var shell: String?

        @Option(
            name: .long,
            help: ArgumentHelp(
                "The path of the aviary command the shims run. Default: this command.",
                valueName: "path"))
        var command: String?

        @Flag(name: .long, help: "Write the changes. Default: off, only the plan is shown.")
        var yes = false

        func perform(in context: CLIContext) async -> Int32 {
            guard let target = ShimsCommand.resolveShell(shell, context: context) else {
                context.printError("Unknown shell. Use --shell zsh, bash or fish.")
                return ExitStatus.usage
            }
            let installer = ShimsCommand.installer(
                context: context, command: command ?? ShimsCommand.ownPath(context: context))
            do {
                let changes = try installer.plan(shell: target)
                for change in changes {
                    context.print("\(yes ? "Write" : "Would write") \(change.path):")
                    for line in change.lines { context.print("    " + line) }
                }
                guard yes else {
                    context.print("Nothing was written. Run again with --yes to write.")
                    return ExitStatus.valid
                }
                try installer.install(shell: target)
                context.print("Done. Open a new terminal window, then run: aviary shims check")
                return ExitStatus.valid
            } catch {
                context.printError("\(error)")
                return ExitStatus.failure
            }
        }
    }

    struct Check: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Ask a login shell what it finds for each agent command, such as claude.")

        @Option(
            name: .long,
            help: ArgumentHelp(
                "The path of the shell program to ask. Default: $SHELL.", valueName: "path"))
        var shellPath: String?

        func perform(in context: CLIContext) async -> Int32 {
            let path = shellPath ?? context.environment["SHELL"] ?? "/bin/zsh"
            let installer = ShimsCommand.installer(context: context, command: "/")
            var status = ExitStatus.valid
            for (name, result) in installer.checkAll(shellPath: path) {
                switch result {
                case .installed:
                    context.print("OK: \(name) in a login shell is the Aviary shim.")
                case .shadowed(let winner):
                    context.printError(
                        "Shadowed: \(name) in a login shell is \(winner), not the Aviary shim. "
                            + "It runs on this Mac, not in a VM.")
                    // Spec is silent on the exit status of a failed check: 1.
                    status = 1
                case .missing:
                    context.printError("Missing: a login shell finds no \(name).")
                    status = 1
                }
            }
            return status
        }
    }

    struct Remove: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove the block from the startup files and delete the shims.")

        @Option(
            name: .long,
            help: ArgumentHelp(
                "Only this shell's file: zsh, bash or fish. Default: all three.",
                valueName: "shell"))
        var shell: String?

        @Flag(name: .long, help: "Do the removal. Default: off, only say what would happen.")
        var yes = false

        func perform(in context: CLIContext) async -> Int32 {
            var shells = ShimShell.allCases
            if let shell {
                guard let one = ShimShell(rawValue: shell) else {
                    context.printError("Unknown shell. Use --shell zsh, bash or fish.")
                    return ExitStatus.usage
                }
                shells = [one]
            }
            let installer = ShimsCommand.installer(context: context, command: "/")
            guard yes else {
                let names = installer.shims.map { "~/.aviary/bin/" + $0.name }
                context.print(
                    "Would remove the Aviary block from "
                        + shells.map(\.startupFile).joined(separator: ", ")
                        + " and delete " + names.joined(separator: ", ")
                        + ", and undo `aviary desktop enable` (the marked lines in "
                        + "~/.ssh/config and ~/.aviary/ssh/config)"
                        + ". Run again with --yes.")
                return ExitStatus.valid
            }
            do {
                try installer.remove(shells: shells)
                try DesktopSSHSetup(home: context.homeDirectory).disable()
                context.print("Removed.")
                return ExitStatus.valid
            } catch {
                context.printError("\(error)")
                return ExitStatus.failure
            }
        }
    }

    /// An installer for the context's home folder, with the shims of the definitions in the
    /// context's agents folder (not the folder of this process).
    static func installer(context: CLIContext, command: String) -> ShimInstaller {
        ShimInstaller(
            home: context.homeDirectory, command: command,
            agents: ShimAgent.load(folder: context.agentsFolder))
    }

    static func resolveShell(_ name: String?, context: CLIContext) -> ShimShell? {
        if let name { return ShimShell(rawValue: name) }
        return ShimShell(path: context.environment["SHELL"] ?? "/bin/zsh")
    }

    /// The path of the running command, made absolute.
    static func ownPath(context: CLIContext) -> String {
        let raw = Bundle.main.executablePath ?? CommandLine.arguments[0]
        return context.absolutePath(raw)
    }
}
