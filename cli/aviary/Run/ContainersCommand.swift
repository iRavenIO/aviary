import ArgumentParser
import AviaryKit
import Foundation

/// `aviary containers`: the containers of a run, and a container's log.
/// Every text comes from the run's VM and is printed through `SafeText`.
///
/// `containers <run>` lists (the default subcommand); `containers logs <run> <name>` prints a
/// log, and with `--follow` keeps printing it.
struct ContainersCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "containers",
        abstract: "List the containers of a run, or print a container's log.",
        discussion: """
            The run's VM has docker and docker compose (Podman, no root needed). The list is \
            the last one the VM sent. A run whose image is older than containers support has \
            none.
            """,
        subcommands: [List.self, Logs.self],
        defaultSubcommand: List.self)

    /// The line for a run whose guest has no containers (guest protocol below 10).
    static let unsupportedLine =
        "This run's image is older than containers support; it has no containers."

    /// The line printed where log bytes were no longer kept or the log began again.
    static let gapLine = "--- earlier log lines are no longer kept ---"

    /// The most `containerLog` calls with bytes one read makes before it stops or pauses.
    static let maxReads = ContainerLimits.logKeptBytes / ContainerLimits.logReplyBytes + 2

    /// The most 250 ms waits a read without `--follow` makes for the log to arrive: 5 s.
    static let maxWaits = 20

    /// Seconds between two list calls while following: the daemon keeps the VM's list coming
    /// for about ten seconds after a call, so asking every five keeps its watch on.
    static let listEvery = 5

    /// The container of `list` named `name`: its name, else its id, else the one id that
    /// starts with `name`.
    static func find(_ name: String, in list: [ContainerRow]) -> ContainerRow? {
        if let row = list.first(where: { $0.name == name }) { return row }
        if let row = list.first(where: { $0.id == name }) { return row }
        let prefixed = list.filter { !name.isEmpty && $0.id.hasPrefix(name) }
        return prefixed.count == 1 ? prefixed.first : nil
    }

    /// The table of `rows`. Names, images and ports come from the VM and are cleaned.
    static func table(_ rows: [ContainerRow], style: TerminalStyle = .plain) -> String {
        guard !rows.isEmpty else { return style.empty("No containers.") }
        let lines = rows.map { row -> [String] in
            [
                ListSupport.cell(row.name, limit: 40), ListSupport.cell(String(row.id.prefix(12))),
                ListSupport.cell(row.image, limit: 50), stateText(row),
                ListSupport.cell(row.ports, limit: 50), ListSupport.cell(row.project, limit: 30),
            ]
        }
        return ListSupport.table(
            [["NAME", "ID", "IMAGE", "STATE", "PORTS", "PROJECT"]] + lines, style: style)
    }

    /// "running", "created", or "exited (2)".
    static func stateText(_ row: ContainerRow) -> String {
        guard row.state == .exited, row.exitCode >= 0 else { return row.state.rawValue }
        return "exited (\(row.exitCode))"
    }

    struct List: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the containers of a run: name, id, image, state, ports and project.")

        @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"), completion: .runIds)
        var runId: String

        @Flag(help: "Print JSON in place of the table.")
        var json = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: ListServices) async -> Int32 {
            let connection: DaemonConnection
            switch await ListSupport.connect(services.launcher, context: context) {
            case .success(let made): connection = made
            case .failure(let failure): return failure.status
            }
            defer { connection.close() }
            let reply: ContainersReply
            do {
                reply = try await connection.containers(ContainersRequest(runId: runId))
            } catch {
                return ListSupport.report(
                    error, what: "the containers could not be read.", context: context)
            }
            if json {
                do {
                    context.print(try ListSupport.json(reply))
                } catch {
                    context.printError(
                        RunText.prefix + "the containers could not be written as JSON.")
                    return ExitStatus.failure
                }
                return ExitStatus.valid
            }
            guard reply.supported else {
                context.print(ContainersCommand.unsupportedLine)
                return ExitStatus.valid
            }
            context.print(ContainersCommand.table(reply.containers, style: context.listStyle))
            return ExitStatus.valid
        }
    }

    struct Logs: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the log of a container of a run.",
            discussion: """
                The daemon keeps the newest 256 KiB of a container's log. With --follow the \
                log goes on printing until the container is gone or you press Control-C.
                """)

        @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"), completion: .runIds)
        var runId: String

        @Argument(
            help: ArgumentHelp(
                "The container's name, or its id or the start of its id.", valueName: "name"))
        var name: String

        @Flag(help: "Keep printing new log lines until the container is gone.")
        var follow = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(
            in context: CLIContext, services: ListServices,
            pause: @Sendable () async -> Void = {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            },
            wait: @Sendable () async -> Void = {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        ) async -> Int32 {
            let connection: DaemonConnection
            switch await ListSupport.connect(services.launcher, context: context) {
            case .success(let made): connection = made
            case .failure(let failure): return failure.status
            }
            defer { connection.close() }
            do {
                let list = try await connection.containers(ContainersRequest(runId: runId))
                guard list.supported else {
                    context.print(ContainersCommand.unsupportedLine)
                    return ExitStatus.valid
                }
                guard let row = ContainersCommand.find(name, in: list.containers) else {
                    context.printError(
                        RunText.prefix + "the run has no container "
                            + SafeText.clean(name, keepNewlines: false) + ".")
                    return ExitStatus.failure
                }
                var printer = LogPrinter()
                var after = 0
                var reads = 0
                var tick = 0
                var waits = 0
                var settled = false
                while true {
                    let reply = try await connection.containerLog(
                        ContainerLogRequest(runId: runId, id: row.id, after: after))
                    guard reply.supported else {
                        context.print(ContainersCommand.unsupportedLine)
                        return ExitStatus.valid
                    }
                    if reply.missed && printer.started {
                        printer.flush(to: context)
                        context.print(ContainersCommand.gapLine)
                    }
                    printer.add(reply.data, to: context)
                    after = reply.next
                    if !reply.data.isEmpty {
                        reads += 1
                        settled = false
                        if reads < ContainersCommand.maxReads { continue }
                    }
                    if !follow, reply.data.isEmpty, waits < ContainersCommand.maxWaits,
                        !printer.started || !settled
                    {
                        // The daemon asks the VM for a log only on the first call, so the
                        // first reads come back empty until the VM sends it. Wait for it, and
                        // once it comes, wait once more for the rest.
                        if printer.started { settled = true }
                        waits += 1
                        await wait()
                        if Task.isCancelled { return ExitStatus.failure }
                        continue
                    }
                    guard follow else { break }
                    if Task.isCancelled { return ExitStatus.failure }
                    await pause()
                    if Task.isCancelled { return ExitStatus.failure }
                    reads = 0
                    tick += 1
                    if tick % ContainersCommand.listEvery == 0 {
                        // Keeps the daemon's watch of the run's containers on.
                        let now = try await connection.containers(ContainersRequest(runId: runId))
                        if !now.containers.contains(where: { $0.id == row.id }) {
                            printer.flush(to: context)
                            context.printNote(
                                RunText.prefix + "the container "
                                    + SafeText.clean(row.name, keepNewlines: false)
                                    + " is gone.")
                            return ExitStatus.valid
                        }
                    }
                }
                printer.flush(to: context)
                return ExitStatus.valid
            } catch {
                return ListSupport.report(
                    error, what: "the container's log could not be read.", context: context)
            }
        }
    }
}

/// Prints log bytes line by line, each line cleaned. A line is held until its end arrives, so
/// a character or escape sequence cut by a reply boundary is not printed in pieces.
struct LogPrinter {
    private var pending = Data()
    /// True once any byte was added.
    private(set) var started = false

    mutating func add(_ data: Data, to context: CLIContext) {
        guard !data.isEmpty else { return }
        started = true
        pending.append(data)
        while let end = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<end]
            pending = Data(pending[(end + 1)...])
            context.print(Self.clean(line))
        }
        // A line longer than one reply is printed as it is, so the buffer stays small.
        if pending.count > ContainerLimits.logReplyBytes { flush(to: context) }
    }

    /// Prints what is held, if anything.
    mutating func flush(to context: CLIContext) {
        guard !pending.isEmpty else { return }
        context.print(Self.clean(pending))
        pending = Data()
    }

    private static func clean(_ line: Data) -> String {
        SafeText.clean(String(decoding: line, as: UTF8.self), keepNewlines: false)
    }
}
