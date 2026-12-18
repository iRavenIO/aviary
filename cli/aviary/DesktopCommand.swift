import ArgumentParser
import AviaryKit
import Foundation

/// `aviary desktop enable|disable|status` (desktop SSH plan, D7): makes Aviary appear in Claude
/// Desktop's SSH list, only when the person asks.
struct DesktopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "desktop",
        abstract: "Let Claude Desktop reach your Aviary Desktop run over SSH.",
        discussion: """
            `enable` writes ~/.aviary/ssh/config and adds three marked lines at the top of \
            ~/.ssh/config that include it. `disable` removes those lines and that file, and \
            nothing else. Nothing changes until you run `enable`.
            """,
        subcommands: [Enable.self, Disable.self, Status.self])

    static let lastStep =
        "In Claude Desktop: Code tab, New session, Runs on > Add SSH connection, host: aviary"

    struct Enable: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add the host \"aviary\" to your SSH configuration.")

        @Flag(name: .long, help: "Do not ask. Needed when there is no terminal.")
        var yes = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(
                in: context, services: .live(context: context),
                executable: SSHConfigCommand.runningExecutable())
        }

        func perform(in context: CLIContext, services: RunServices, executable: String?) async
            -> Int32
        {
            let prefix = "aviary desktop: "
            let setup = DesktopSSHSetup(home: context.homeDirectory)
            guard var command = try? SSHConfigCommand.parse(["desktop"]) else {
                context.printError(prefix + "internal error")
                return ExitStatus.failure
            }
            command.runId = SSHProxyCommand.desktopTarget
            let block: String
            switch await command.block(in: context, services: services, executable: executable) {
            case .success(let text): block = text
            case .failure(let status): return status.rawValue
            }
            context.print(
                """
                This will:
                  - write ~/.aviary/ssh/config with the host "aviary" (mode 0600)
                  - add these lines at the top of ~/.ssh/config, and change nothing else:
                      \(DesktopSSHSetup.beginMarker)
                      \(DesktopSSHSetup.includeLine)
                      \(DesktopSSHSetup.endMarker)
                Undo it with: aviary desktop disable
                """)
            if !yes {
                guard context.interactive else {
                    context.printError(
                        prefix + "there is no terminal to ask you on. Run again with --yes.")
                    return ExitStatus.usage
                }
                guard agrees(context) else {
                    context.print("Nothing was changed.")
                    return ExitStatus.valid
                }
            }
            do {
                try setup.enable(block: block)
            } catch {
                context.printError(prefix + SafeText.clean("\(error)", keepNewlines: false))
                return ExitStatus.failure
            }
            context.print("Enabled. One step is left.\n" + DesktopCommand.lastStep)
            return ExitStatus.valid
        }

        private func agrees(_ context: CLIContext) -> Bool {
            let question = "Make these changes?"
            switch Forms.confirm(question, yes: false, context: context) {
            case .confirmed: return true
            case .declined: return false
            case .cannotAsk:
                context.writeError(question + " [y/N] ")
                let answer = context.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
                return answer == "y" || answer == "yes"
            }
        }
    }

    struct Disable: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove the host \"aviary\" from your SSH configuration.")

        func perform(in context: CLIContext) async -> Int32 {
            do {
                try DesktopSSHSetup(home: context.homeDirectory).disable()
            } catch {
                context.printError(
                    "aviary desktop: " + SafeText.clean("\(error)", keepNewlines: false))
                return ExitStatus.failure
            }
            context.print("Disabled. The Aviary lines are gone from ~/.ssh/config.")
            return ExitStatus.valid
        }
    }

    struct Status: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Say whether the host \"aviary\" is set up.")

        func perform(in context: CLIContext) async -> Int32 {
            do {
                switch try DesktopSSHSetup(home: context.homeDirectory).status() {
                case .enabled: context.print("enabled")
                case .notEnabled: context.print("not enabled")
                case .damaged:
                    context.print(
                        "damaged: the marked lines and ~/.aviary/ssh/config do not match. "
                            + "Run `aviary desktop enable` to repair or `aviary desktop disable`.")
                }
                return ExitStatus.valid
            } catch {
                context.printError(
                    "aviary desktop: " + SafeText.clean("\(error)", keepNewlines: false))
                return ExitStatus.failure
            }
        }
    }
}
