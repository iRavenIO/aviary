import ArgumentParser
import AviaryKit
import Foundation

/// `aviary network`: the hosts the runs of all agents reached, from the
/// network events of `allEvents` (`networkOnly`), most requests first.
struct NetworkCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "network", abstract: "List the hosts the runs of all agents reached.",
        discussion: """
            \"network block\" and \"network unblock\" change the project's block list \
            (run.network.deny): hosts the run may never reach, in either network mode. A change \
            is saved for the project and holds from the next start or Resume.
            """,
        subcommands: [Block.self, Unblock.self])

    /// Events per call.
    static let pageSize = AllEventsRequest.defaultLimit
    /// The most calls one listing makes.
    static let maxPages = 10
    /// The most events one listing reads: ten pages.
    static let maxEvents = pageSize * maxPages
    /// The longest host kept, as the app keeps it (`EventRows.hostLimit`).
    static let hostLimit = 255

    @OptionGroup var filters: AllAgentsFilters

    @Flag(help: "Only the hosts with at least one blocked request.")
    var blocked = false

    @Option(
        parsing: .unconditional,
        help: ArgumentHelp(
            "The most network events to read, 1 to 2000 (default 2000).", valueName: "n"))
    var limit: String?

    @Option(
        help: ArgumentHelp(
            "With --follow, only the network events of this run.", valueName: "run"),
        completion: .runIds)
    var run: String?

    @Flag(
        help:
            "With --json and --run, print each network event as one JSON line, oldest first, until the run has ended."
    )
    var follow = false

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(
        in context: CLIContext, services: ListServices, pollInterval: Duration = .seconds(1)
    ) async -> Int32 {
        if follow || run != nil {
            guard follow, run != nil, filters.json else {
                context.printError(
                    "aviary: --follow needs --run and --json, and --run needs --follow.")
                return ExitStatus.usage
            }
            guard filters.agent == nil, filters.project == nil, filters.since == nil, limit == nil,
                !blocked
            else {
                context.printError(
                    "aviary: --follow takes no --agent, --project, --since, --limit or --blocked.")
                return ExitStatus.usage
            }
            return await followRun(
                run ?? "", in: context, services: services, pollInterval: pollInterval)
        }
        var request: AllEventsRequest
        switch filters.request(now: services.now()) {
        case .success(let made): request = made
        case .failure(let refusal): return ListSupport.refuse(refusal, context: context)
        }
        let wanted: Int
        switch ListSupport.limit(limit, default: Self.maxEvents, max: Self.maxEvents) {
        case .success(let value): wanted = value
        case .failure(let refusal): return ListSupport.refuse(refusal, context: context)
        }
        request.networkOnly = true
        let connection: DaemonConnection
        switch await ListSupport.connect(services.launcher, context: context) {
        case .success(let made): connection = made
        case .failure(let failure): return failure.status
        }
        defer { connection.close() }
        var items: [AllEventsItem] = []
        var cut = false
        do {
            for _ in 0..<Self.maxPages {
                request.limit = min(Self.pageSize, wanted - items.count)
                let page = try await connection.allEvents(request)
                items += page.items.prefix(wanted - items.count)
                // Older events are left unread when the last page read still had a next one.
                cut = page.nextCursor != nil && !page.items.isEmpty
                guard cut, items.count < wanted else { break }
                request.cursor = page.nextCursor
            }
        } catch {
            return ListSupport.report(
                error, what: "the network events could not be read.", context: context)
        }
        var rows = Self.hostRows(items)
        if blocked { rows = rows.filter { $0.blocked > 0 } }
        if filters.json {
            do {
                context.print(
                    try ListSupport.json(NetworkJSON(hosts: rows, events: items.count, cut: cut)))
            } catch {
                context.printError(RunText.prefix + "the hosts could not be written as JSON.")
                return ExitStatus.failure
            }
        } else {
            context.print(
                Self.text(rows, timeZone: services.timeZone, style: context.listStyle))
            if cut {
                context.print(
                    "Only the newest \(items.count) network events were read; older ones are "
                        + "not counted. Narrow --since, --agent or --project to see them.")
            }
        }
        return ExitStatus.valid
    }

    /// `--follow`: one compact JSON line per network event of the run, oldest first, flushed per
    /// line by the print. It polls `events` from the last id read every `pollInterval` and ends
    /// when the run's state is an end state and no event is left.
    func followRun(
        _ runId: String, in context: CLIContext, services: ListServices, pollInterval: Duration
    ) async -> Int32 {
        let connection: DaemonConnection
        switch await ListSupport.connect(services.launcher, context: context) {
        case .success(let made): connection = made
        case .failure(let failure): return failure.status
        }
        defer { connection.close() }
        var after = 0
        do {
            while true {
                let page = try await connection.events(
                    EventsRequest(
                        runId: runId, afterId: after, limit: EventsRequest.maxLimit,
                        kinds: AllEventsRequest.networkKinds))
                for event in page.events where event.id > after {
                    after = event.id
                    context.print(try Self.jsonLine(event))
                }
                after = max(after, page.lastId)
                if page.hasMore { continue }
                switch page.state {
                case .completed, .failed, .interrupted: return ExitStatus.valid
                default: break
                }
                try await Task.sleep(for: pollInterval)
            }
        } catch is CancellationError {
            return ExitStatus.failure
        } catch is EncodingError {
            context.printError(RunText.prefix + "an event could not be written as JSON.")
            return ExitStatus.failure
        } catch {
            return ListSupport.report(
                error, what: "the network events could not be read.", context: context)
        }
    }

    /// One value as one line of JSON, with the escapes of `ListSupport.json` for the characters
    /// a terminal could act on.
    static func jsonLine(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let text = String(decoding: try encoder.encode(value), as: UTF8.self)
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x2028, 0x2029, 0x202A...0x202E,
                0x2066...0x2069:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// One host: its requests over the events read.
    struct HostRow: Encodable, Equatable {
        var host: String
        var requests: Int
        var blocked: Int
        var agents: [String]
        var lastTs: EpochMicroseconds
    }

    /// The hosts of `items`, most requests first, then by host.
    // This mirrors the app's `AllNetworkModel.hostRows` (apps/Aviary/Core/Sources/
    // AllNetworkModel.swift) and `NetworkMapModel.isConnection`: only `net` and `blocked` events
    // are requests, a `dns` event is a lookup and adds nothing; an event is blocked when its kind
    // or its status is `blocked`; the host is the `host` attribute, else the `address`, else
    // "Unknown host", grouped without regard to case. The app sorts by the newest request; the
    // CLI sorts by requests, as the task asks.
    static func hostRows(_ items: [AllEventsItem]) -> [HostRow] {
        var sums: [String: HostRow] = [:]
        var agents: [String: Set<String>] = [:]
        for item in items where item.event.kind == .net || item.event.kind == .blocked {
            var host = String(attribute(item.event, "host").prefix(hostLimit))
            if host.isEmpty { host = String(attribute(item.event, "address").prefix(hostLimit)) }
            if host.isEmpty { host = "Unknown host" }
            let key = host.lowercased()
            var sum =
                sums[key] ?? HostRow(host: host, requests: 0, blocked: 0, agents: [], lastTs: .min)
            sum.requests += 1
            if item.event.kind == .blocked || item.event.status == .blocked { sum.blocked += 1 }
            sum.lastTs = max(sum.lastTs, item.event.ts)
            sums[key] = sum
            agents[key, default: []].insert(item.agentId)
        }
        return sums.map { key, sum in
            var row = sum
            row.agents = (agents[key] ?? []).sorted()
            return row
        }
        .sorted { a, b in
            a.requests != b.requests
                ? a.requests > b.requests : a.host.lowercased() < b.host.lowercased()
        }
    }

    /// A text attribute of the event, as the app reads it: a string, or a whole number.
    private static func attribute(_ event: Event, _ key: String) -> String {
        guard case .object(let object)? = event.attrs else { return "" }
        switch object[key] {
        case .string(let text)?: return text
        case .int(let number)?: return String(number)
        default: return ""
        }
    }

    /// The host table. Hosts and agent ids come from the runs and are cleaned.
    static func text(
        _ rows: [HostRow], timeZone: TimeZone, style: TerminalStyle = .plain
    ) -> String {
        guard !rows.isEmpty else { return style.empty("No network requests.") }
        let lines = rows.map { row -> [String] in
            [
                ListSupport.cell(row.host, limit: 60), String(row.requests), String(row.blocked),
                ListSupport.timeText(row.lastTs, timeZone: timeZone),
                ListSupport.cell(row.agents.joined(separator: ", "), limit: 80),
            ]
        }
        return ListSupport.table(
            [["HOST", "REQUESTS", "BLOCKED", "LAST", "AGENTS"]] + lines, style: style)
    }
}

/// The JSON form of `aviary network`: the raw values, escaped by the encoder.
struct NetworkJSON: Encodable {
    var hosts: [NetworkCommand.HostRow]
    /// The network events read.
    var events: Int
    /// True when older events were left unread.
    var cut: Bool
}

extension NetworkCommand {
    /// Reads the project's block list through the run, changes it and saves it whole, as the
    /// app's editor does (`setProjectSetting`, key `run.network.deny`). The host is checked here
    /// with the rule of the schema; the daemon checks it again.
    static func changeBlockList(
        runId: String, host: String, add: Bool, in context: CLIContext, services: RunServices
    ) async -> Int32 {
        let entry = host.trimmingCharacters(in: .whitespaces)
        guard ProjectSettingLimits.isHostPatternForm(entry) else {
            context.printError(
                "aviary: " + SafeText.clean(entry, keepNewlines: false)
                    + " is not a host name; give a name such as tracker.example or *.tracker.example"
            )
            return ExitStatus.usage
        }
        let key = RunSettingKey.networkDeny.rawValue
        let (made, status) = await SettingsCommand.connect(services, context: context)
        guard let connection = made else { return status }
        defer { connection.close() }
        do {
            let rows = try await connection.runSettings(RunSettingsRequest(runId: runId)).rows
            var list = rows.first { $0.key == key }?.projectValues ?? []
            if add {
                guard !list.contains(entry) else {
                    context.print(
                        SafeText.clean(entry, keepNewlines: false)
                            + " is already on the block list.")
                    return ExitStatus.valid
                }
                guard list.count < ProjectSettingLimits.maxHostPatterns else {
                    context.printError(
                        "aviary: the block list holds at most \(ProjectSettingLimits.maxHostPatterns) hosts"
                    )
                    return ExitStatus.usage
                }
                list.append(entry)
            } else {
                guard list.contains(entry) else {
                    context.print(
                        SafeText.clean(entry, keepNewlines: false)
                            + " is not on the project's block list.")
                    return ExitStatus.valid
                }
                list.removeAll { $0 == entry }
            }
            var request = SetProjectSettingRequest(runId: runId, key: key)
            request.values = list.isEmpty ? nil : list
            _ = try await connection.setProjectSetting(request)
            context.print(
                SafeText.clean(entry, keepNewlines: false)
                    + (add ? " is on the block list." : " is off the block list.")
                    + " It holds from the next start or Resume.")
            return ExitStatus.valid
        } catch {
            return SettingsCommand.report(
                error, what: "the block list could not be changed.", context: context)
        }
    }

    struct Block: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add a host to the project's block list. It holds from the next start.")

        @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"), completion: .runIds)
        var runId: String

        @Argument(
            help: ArgumentHelp(
                "The host to block, such as tracker.example or *.tracker.example.",
                valueName: "host"))
        var host: String

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: RunServices) async -> Int32 {
            await NetworkCommand.changeBlockList(
                runId: runId, host: host, add: true, in: context, services: services)
        }
    }

    struct Unblock: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a host from the project's block list. It holds from the next start.")

        @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"), completion: .runIds)
        var runId: String

        @Argument(
            help: ArgumentHelp("The host to take off the block list.", valueName: "host"))
        var host: String

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: RunServices) async -> Int32 {
            await NetworkCommand.changeBlockList(
                runId: runId, host: host, add: false, in: context, services: services)
        }
    }
}
