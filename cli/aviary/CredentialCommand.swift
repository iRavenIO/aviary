import ArgumentParser
import AviaryKit
import Foundation

/// `aviary credential set, list, remove`.
///
/// The commands ask the daemon through XPC. The secret never comes from an argument, a file
/// path or the environment, and no command prints it.
struct CredentialCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "credential",
        abstract: "Store, list and remove the credentials the gateway adds to requests.",
        discussion: """
            A credential is a secret kept in the Keychain. The agent never sees it: it sees \
            a placeholder, and the gateway swaps in the secret for the hosts you name.

            "set" reads the secret from a prompt that does not echo, or from standard input \
            when it is not a terminal. It never takes the secret from an argument, a file \
            path or the environment.
            """,
        subcommands: [Set.self, List.self, Remove.self])
}

/// What the credential commands need from the outside, injected so tests use a fake daemon
/// and need no terminal.
struct CredentialServices: Sendable {
    var launcher: DaemonLauncher
    /// Reads the secret for `slot`. Throws a `SecretInputError` with a plain message.
    var readSecret: @Sendable (_ slot: String) throws(SecretInputError) -> Data

    static func live(context: CLIContext) -> CredentialServices {
        CredentialServices(
            launcher: .live(
                environment: context.environment, homeDirectory: context.homeDirectory,
                currentDirectory: context.currentDirectory),
            readSecret: { slot throws(SecretInputError) in
                try SecretInput.read(slot: slot, context: context)
            })
    }
}

/// Why no secret could be read. The message never holds secret text.
struct SecretInputError: Error, Equatable {
    var message: String
}

/// Option names that would put a secret where it does not belong, and the reason for each.
enum ForbiddenSecretOption {
    static let names: [String: String] = [
        "--secret":
            "a secret on the command line is kept in the shell history and shown in the process list",
        "--value":
            "a secret on the command line is kept in the shell history and shown in the process list",
        "--token":
            "a secret on the command line is kept in the shell history and shown in the process list",
        "--file":
            "a secret is not read from a file path; a file can be left behind, copied or backed up",
    ]

    /// The reason for `argument` when it is one of the forbidden options (`--name` or
    /// `--name=value`), else `nil`. Only the option name is ever returned, never its value.
    static func refusal(for argument: String) -> (name: String, reason: String)? {
        let name = argument.split(separator: "=", maxSplits: 1).first.map(String.init) ?? argument
        guard let reason = names[name] else { return nil }
        return (name, reason)
    }
}

extension CredentialCommand {
    /// `aviary credential set <slot> [options]`.
    struct Set: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Store or replace the secret of a credential slot.",
            discussion: """
                The secret is read from a prompt with no echo, or from one line of standard \
                input when it is not a terminal. Examples:

                  printf '%s\\n' "$KEY" | aviary credential set anthropic \\
                    --header x-api-key --host api.anthropic.com

                  printf '%s\\n' "$KEY" | aviary credential set openai \\
                    --header Authorization --format 'Bearer {secret}' --host api.openai.com

                A key of your own, which a run gets as a placeholder in a variable:

                  printf '%s\\n' "$TOKEN" | aviary credential set github \\
                    --variable GITHUB_TOKEN --host github.com --host api.github.com
                """)

        @Argument(
            help: ArgumentHelp(
                "The slot name: lowercase letters, digits and hyphens.", valueName: "slot"))
        var slot: String

        @Argument(parsing: .allUnrecognized, help: .hidden)
        var unrecognized: [String] = []

        @Option(
            help: ArgumentHelp(
                "A name to show for the slot. Default: the slot name.", valueName: "text"))
        var label: String?

        @Option(
            help: ArgumentHelp(
                "How the secret reaches a request: header or basic. Default: header.",
                valueName: "kind"))
        var kind: CredentialKindName = .header

        @Option(
            help: ArgumentHelp(
                "The header that carries the secret, such as x-api-key. Needed for kind header. "
                    + "Default: none.",
                valueName: "name"))
        var header: String?

        @Option(
            help: ArgumentHelp(
                "The header value, with {secret} where the secret goes. Kind header only. "
                    + "Default: the secret alone.",
                valueName: "text"))
        var format: String?

        @Option(
            name: .customLong("host"),
            help: ArgumentHelp(
                "A host the secret may be sent to. Repeat the option for more hosts. Default: "
                    + "none.",
                valueName: "host"))
        var hosts: [String] = []

        @Option(
            help: ArgumentHelp(
                "The text the placeholder starts with. Default: avx_ph_.", valueName: "text"))
        var placeholderPrefix: String?

        @Option(
            help: ArgumentHelp(
                "For a key of your own: the variable of a run that holds the placeholder, such "
                    + "as GITHUB_TOKEN. Without --header the key goes where an API token and "
                    + "Git over HTTPS expect it. Default: none.",
                valueName: "name"))
        var variable: String?

        @Option(
            name: .customLong("project"),
            help: ArgumentHelp(
                "A project that may use the key, by its id. Repeat the option for more. "
                    + "Default: every project.",
                valueName: "id"))
        var projects: [String] = []

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: CredentialServices) async -> Int32 {
            if let status = refuseOptions(in: context) { return status }
            if variable == nil, !projects.isEmpty {
                return usage("--project needs --variable <name>.", context)
            }
            let ownKey = variable != nil && kind == .header && header == nil && format == nil
            if kind == .header, header == nil, !ownKey {
                return usage("a header credential needs --header <name>.", context)
            }
            if kind == .basic, header != nil || format != nil {
                return usage("a basic auth credential takes no --header and no --format.", context)
            }
            if hosts.isEmpty {
                return usage("name at least one host with --host <host>.", context)
            }
            var secret: Data
            do {
                secret = try services.readSecret(slot)
            } catch {
                context.printError(
                    RunText.prefix + SafeText.clean(error.message, keepNewlines: false))
                return ExitStatus.usage
            }
            defer { Self.wipe(&secret) }
            guard !secret.isEmpty else {
                return usage("the secret is empty; nothing was stored.", context)
            }
            let request = SetCredentialRequest(
                slot: slot, label: label ?? slot, kind: kind,
                header: ownKey ? "authorization" : header,
                format: ownKey ? "Bearer {secret}" : format, hosts: hosts,
                placeholderPrefix: placeholderPrefix, variable: variable,
                projects: projects.isEmpty ? nil : projects)
            let (made, status) = await ImageClient.connect(
                ImageServices(launcher: services.launcher, signals: { SystemSignalSource() }),
                context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let saved = try await connection.setCredential(request, secret: secret)
                Self.wipe(&secret)
                context.print(
                    "Stored credential \(ImageText.safe(saved.slot)) (\(ImageText.safe(saved.label)))."
                )
                return ExitStatus.valid
            } catch {
                return ImageClient.fail(error, context: context)
            }
        }

        /// Refuses a forbidden secret option anywhere in `arguments` when they are the arguments
        /// of `credential set`. Used before parsing, so an option that stands before the slot
        /// gets its reason too. Prints the option name only, never its value.
        static func refuseSecretOptions(in arguments: [String], context: CLIContext) -> Int32? {
            guard arguments.count >= 2, arguments[0] == "credential", arguments[1] == "set" else {
                return nil
            }
            for argument in arguments.dropFirst(2) {
                if let refusal = ForbiddenSecretOption.refusal(for: argument) {
                    context.printError(refusalText(refusal))
                    return ExitStatus.usage
                }
            }
            return nil
        }

        private static func refusalText(_ refusal: (name: String, reason: String)) -> String {
            RunText.prefix + "\(refusal.name) is not accepted: \(refusal.reason). "
                + "Type the secret at the prompt, or pipe it in on standard input."
        }

        /// A status when an argument is a forbidden secret option or is not known.
        private func refuseOptions(in context: CLIContext) -> Int32? {
            for argument in unrecognized {
                if let refusal = ForbiddenSecretOption.refusal(for: argument) {
                    context.printError(Self.refusalText(refusal))
                    return ExitStatus.usage
                }
            }
            if let first = unrecognized.first {
                // Never echo the text: a mistyped secret could be in it.
                let isOption = first.hasPrefix("-")
                return usage(
                    isOption
                        ? "unknown option \(String(first.split(separator: "=").first ?? "")). "
                            + "Run aviary credential set --help."
                        : "unexpected argument. The slot is the only argument; the secret is not "
                            + "an argument.", context)
            }
            return nil
        }

        private func usage(_ text: String, _ context: CLIContext) -> Int32 {
            context.printError(RunText.prefix + text)
            return ExitStatus.usage
        }

        /// Overwrites the bytes of `data` and empties it, where the language allows.
        static func wipe(_ data: inout Data) {
            data.withUnsafeMutableBytes { buffer in
                if let base = buffer.baseAddress {
                    _ = memset_s(base, buffer.count, 0, buffer.count)
                }
            }
            data = Data()
        }
    }

    /// `aviary credential list [--json]`.
    struct List: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the credential slots. A secret is never shown.")

        @Flag(help: "Print the slots as JSON. Default: a table.")
        var json = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: CredentialServices) async -> Int32 {
            let (made, status) = await ImageClient.connect(
                ImageServices(launcher: services.launcher, signals: { SystemSignalSource() }),
                context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let slots = try await connection.listCredentials()
                if json {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    context.print(String(decoding: try encoder.encode(slots), as: UTF8.self))
                } else {
                    Self.show(slots, in: context)
                }
                return ExitStatus.valid
            } catch {
                return ImageClient.fail(error, context: context)
            }
        }

        private static func show(_ slots: [CredentialSummary], in context: CLIContext) {
            guard !slots.isEmpty else {
                context.print("No credentials. Add one with: aviary credential set <slot>")
                return
            }
            var rows = [
                ["Slot", "Label", "Kind", "Hosts", "Prefix", "Secret", "Variable", "Projects"]
            ]
            for slot in slots {
                rows.append([
                    ImageText.safe(slot.slot), ImageText.safe(slot.label), slot.kind.rawValue,
                    slot.hosts.map(ImageText.safe).joined(separator: ","),
                    slot.formatPrefix.isEmpty
                        ? "-" : "\"" + ImageText.safe(slot.formatPrefix) + "\"",
                    slot.hasSecret ? "stored" : "missing",
                    slot.variable.map(ImageText.safe) ?? "-",
                    slot.variable == nil
                        ? "-"
                        : slot.projects?.map(ImageText.safe).joined(separator: ",") ?? "all",
                ])
            }
            for line in ImageText.table(rows, style: context.listStyle) { context.print(line) }
        }
    }

    /// `aviary credential remove <slot>`.
    struct Remove: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a credential slot and its secret.",
            discussion: """
                At a terminal the command asks first, and No is the default. Without a \
                terminal it removes nothing unless --yes is given.
                """)

        @Argument(help: ArgumentHelp("The slot name to remove.", valueName: "slot"))
        var slot: String

        @Flag(help: "Remove without asking. Needed when this is not a terminal.")
        var yes = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: CredentialServices) async -> Int32 {
            let question =
                "Remove the credential \(ImageText.safe(slot)) and its secret?"
            let answer = Forms.confirm(
                question, keep: "Keep the credential", act: "Remove it and its secret", yes: yes,
                context: context)
            guard answer == .confirmed else {
                return Forms.refuse(answer, what: "removing a credential", context: context)
            }
            let (made, status) = await ImageClient.connect(
                ImageServices(launcher: services.launcher, signals: { SystemSignalSource() }),
                context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            let waiting = Waiting("Removing the credential", context: context)
            do {
                let removed = try await connection.removeCredential(slot)
                waiting.end()
                context.result(
                    .success, "Removed credential \(ImageText.safe(removed.slot)) and its secret.")
                return ExitStatus.valid
            } catch {
                waiting.end()
                return ImageClient.failResult(error, context: context)
            }
        }
    }
}

extension CredentialKindName: ExpressibleByArgument {}
