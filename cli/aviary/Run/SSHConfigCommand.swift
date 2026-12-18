import ArgumentParser
import AviaryKit
import Foundation

/// `aviary ssh-config <run>` (desktop SSH plan, D4): prints the `Host` block that lets `ssh`,
/// and tools that read `~/.ssh/config`, reach a run's SSH gate through `aviary ssh-proxy`.
struct SSHConfigCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "ssh-config",
        abstract: "Print the SSH configuration block for a run.",
        discussion: """
            Add the block to ~/.ssh/config, then use `ssh aviary-<run>`. The block names the \
            person's Aviary key and the ProxyCommand `aviary ssh-proxy <run>`. Host keys are not \
            checked, on purpose: the connection runs over a private channel to Aviary's own \
            virtual machine, and each run makes a new host key. The run must be started with SSH. \
            `aviary ssh-config desktop` prints the block `Host aviary` for Claude Desktop, which \
            connects to your Desktop run.
            """)

    @Argument(
        help: ArgumentHelp(
            "The id of the run, as `aviary ps` shows it, or `desktop` for your Desktop run.",
            valueName: "run"),
        completion: .runIds)
    var runId: String

    func perform(in context: CLIContext) async -> Int32 {
        await perform(
            in: context, services: .live(context: context), executable: Self.runningExecutable())
    }

    /// The real path of the running `aviary`, or nil when it cannot be found.
    static func runningExecutable() -> String? {
        guard let path = Bundle.main.executablePath else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// `text` as one word of an SSH configuration line, or nil when it cannot be made safe:
    /// a control character or one of `"` `\` `$` and the backtick would change what the line
    /// means. `%` is doubled, as `ssh` expands `%` in these options. The word is in double
    /// quotes when `quoted` or when it holds a space.
    static func word(_ text: String, quoted: Bool) -> String? {
        let refused: Set<Character> = ["\"", "\\", "$", "`"]
        for scalar in text.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return nil
        }
        guard !text.isEmpty, !text.contains(where: { refused.contains($0) }) else { return nil }
        let escaped = text.replacingOccurrences(of: "%", with: "%%")
        return quoted || text.contains(" ") ? "\"" + escaped + "\"" : escaped
    }

    func perform(in context: CLIContext, services: RunServices, executable: String?) async -> Int32
    {
        switch await block(in: context, services: services, executable: executable) {
        case .success(let text):
            context.print(text)
            return ExitStatus.valid
        case .failure(let status):
            return status.rawValue
        }
    }

    /// The `Host` block as text without its last line break, or the exit status after the
    /// message is printed. `aviary desktop enable` uses it too, so the block has one builder.
    func block(
        in context: CLIContext, services: RunServices, executable: String?
    ) async -> Result<String, ExitCode> {
        let prefix = "aviary ssh-config: "
        guard SSHProxyCommand.isPlausible(runId) else {
            context.printError(prefix + "that is not a run id")
            return .failure(ExitCode(ExitStatus.usage))
        }
        guard let executable, executable.hasPrefix("/"),
            let program = Self.word(executable, quoted: true)
        else {
            context.printError(
                prefix + "the path of this program cannot be put in an SSH configuration.")
            return .failure(ExitCode(SSHProxyCommand.unavailable))
        }
        let connection: DaemonConnection
        switch await services.launcher.connect() {
        case .success(let made): connection = made
        case .failure(let failure):
            context.printError(
                prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(failure.reason, keepNewlines: false))
            return .failure(ExitCode(SSHProxyCommand.unavailable))
        }
        defer { connection.close() }
        let keyPath: String
        do {
            keyPath = try await connection.sshKeyPath()
        } catch let error as AviaryError {
            context.printError(prefix + SafeText.clean(error.description, keepNewlines: false))
            return .failure(ExitCode(SSHProxyCommand.unavailable))
        } catch {
            context.printError(prefix + "the key of this Mac could not be found.")
            return .failure(ExitCode(SSHProxyCommand.unavailable))
        }
        guard keyPath.hasPrefix("/"), let identity = Self.word(keyPath, quoted: false) else {
            context.printError(prefix + "the key path cannot be put in an SSH configuration.")
            return .failure(ExitCode(SSHProxyCommand.unavailable))
        }
        let isDesktop = runId == SSHProxyCommand.desktopTarget
        let host = isDesktop ? "aviary" : "aviary-" + runId
        let lines = [
            isDesktop
                ? "# Aviary Desktop run. Host keys are not checked on purpose: the connection runs"
                : "# Aviary run \(runId). Host keys are not checked on purpose: the connection runs",
            "# over a private channel to Aviary's own virtual machine, and each run makes a new",
            "# host key.",
            "Host \(host)",
            "    HostName \(host)",
            "    User agent",
            "    IdentityFile \(identity)",
            "    IdentitiesOnly yes",
            "    StrictHostKeyChecking no",
            "    UserKnownHostsFile /dev/null",
            "    LogLevel ERROR",
            "    ConnectTimeout 120",
            "    ProxyCommand \(program) ssh-proxy \(runId)",
        ]
        return .success(lines.joined(separator: "\n"))
    }
}
