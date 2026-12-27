import ArgumentParser
import AviaryKit
import Foundation

/// The filters `aviary activity` and `aviary network` share. The values are read as text and
/// checked by the command, so a refused value gets one clear line and the usage status.
struct AllAgentsFilters: ParsableArguments {
    @Option(help: ArgumentHelp("Only the runs of this agent.", valueName: "id"))
    var agent: String?

    @Option(help: ArgumentHelp("Only the runs of this project.", valueName: "id"))
    var project: String?

    @Option(
        parsing: .unconditional,
        help: ArgumentHelp(
            "Only events of this recent time: a number and m, h or d, as 1h, 24h or 7d.",
            valueName: "duration"))
    var since: String?

    @Flag(help: "Print JSON in place of the table.")
    var json = false

    /// The request's filters, or the line that says why one is refused. The agent and project
    /// ids are checked by the request's own rules, whose messages never echo the value.
    func request(now: Date) -> Result<AllEventsRequest, ListRefusal> {
        var micros: Int64?
        if let since {
            switch ListSupport.sinceMicros(since) {
            case .success(let value): micros = value
            case .failure(let refusal): return .failure(refusal)
            }
        }
        let request = AllEventsRequest(
            from: ListSupport.from(now: now, sinceMicros: micros), agentId: agent,
            projectId: project)
        if let violation = request.violation {
            return .failure(ListRefusal(SafeText.clean(violation.message, keepNewlines: false)))
        }
        return .success(request)
    }
}

/// `aviary activity`: the events of all runs, newest first, after the
/// totals per agent. The same call as the app's Activity page (`allEvents`).
struct ActivityCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "activity", abstract: "List the events of all runs, newest first.")

    static let defaultLimit = 50
    /// The most events one call gives (`AllEventsRequest.maxLimit`).
    static let maxLimit = AllEventsRequest.maxLimit

    @OptionGroup var filters: AllAgentsFilters

    @Option(
        parsing: .unconditional,
        help: ArgumentHelp("The most events to list, 1 to 500 (default 50).", valueName: "n"))
    var limit: String?

    @Option(
        help: ArgumentHelp(
            "Only the events of this run, oldest first. With --follow --json: one JSON line "
                + "per event.", valueName: "run"),
        completion: .runIds)
    var run: String?

    @Flag(help: "With --run and --json: keep printing new events until the run has ended.")
    var follow = false

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(
        in context: CLIContext, services: ListServices,
        pageSize: Int = EventsRequest.maxLimit,
        pause: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 1_000_000_000) }
    ) async -> Int32 {
        if follow && (!filters.json || run == nil) {
            return ListSupport.refuse(
                ListRefusal("--follow needs --run and --json."), context: context)
        }
        if let run {
            return await Self.events(
                ofRun: run, follow: follow, json: filters.json, pageSize: pageSize, pause: pause,
                in: context, services: services)
        }
        var request: AllEventsRequest
        switch filters.request(now: services.now()) {
        case .success(let made): request = made
        case .failure(let refusal): return ListSupport.refuse(refusal, context: context)
        }
        switch ListSupport.limit(limit, default: Self.defaultLimit, max: Self.maxLimit) {
        case .success(let value): request.limit = value
        case .failure(let refusal): return ListSupport.refuse(refusal, context: context)
        }
        request.totals = true
        let connection: DaemonConnection
        switch await ListSupport.connect(services.launcher, context: context) {
        case .success(let made): connection = made
        case .failure(let failure): return failure.status
        }
        defer { connection.close() }
        let page: AllEventsPage
        do {
            page = try await connection.allEvents(request)
        } catch {
            return ListSupport.report(
                error, what: "the events could not be read.", context: context)
        }
        if filters.json {
            do {
                context.print(try ListSupport.json(ActivityJSON(page)))
            } catch {
                context.printError(RunText.prefix + "the events could not be written as JSON.")
                return ExitStatus.failure
            }
        } else {
            context.print(
                Self.text(page, timeZone: services.timeZone, style: context.listStyle))
        }
        return ExitStatus.valid
    }

    /// The events of one run, oldest first, from the run's own `events` call. A page that says
    /// `hasMore` is followed at once. With `follow` the command then polls every second and ends
    /// when the run has ended and a poll finds nothing; without it, when the events are read.
    /// Each event is one line, written (and so flushed) at once; an id is never printed twice.
    static func events(
        ofRun runText: String, follow: Bool, json: Bool, pageSize: Int,
        pause: @Sendable () async -> Void, in context: CLIContext, services: ListServices
    ) async -> Int32 {
        guard RunID(rawValue: runText) != nil else {
            return ListSupport.refuse(ListRefusal("The run id is not valid."), context: context)
        }
        let connection: DaemonConnection
        switch await ListSupport.connect(services.launcher, context: context) {
        case .success(let made): connection = made
        case .failure(let failure): return failure.status
        }
        defer { connection.close() }
        var last = 0
        while true {
            let page: EventsPage
            do {
                page = try await connection.events(
                    EventsRequest(runId: runText, afterId: last, limit: pageSize))
            } catch {
                return ListSupport.report(
                    error, what: "the events could not be read.", context: context)
            }
            var printed = false
            for event in page.events where event.id > last {
                guard let line = line(event, json: json, timeZone: services.timeZone) else {
                    context.printError(
                        RunText.prefix + "the events could not be written as JSON.")
                    return ExitStatus.failure
                }
                context.print(line)
                last = event.id
                printed = true
            }
            if page.hasMore && printed { continue }
            if !follow { return ExitStatus.valid }
            let ended = [RunState.completed, .failed, .interrupted].contains(page.state)
            if ended && !printed { return ExitStatus.valid }
            await pause()
        }
    }

    /// One event as a single line: compact JSON, or the time, kind and cleaned text.
    static func line(_ event: Event, json: Bool, timeZone: TimeZone) -> String? {
        guard json else {
            return [
                ListSupport.timeText(event.ts, timeZone: timeZone), event.kind.rawValue,
                ListSupport.cell(event.summary, limit: 120),
            ].joined(separator: "  ")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(event) else { return nil }
        var out = ""
        for scalar in String(decoding: data, as: UTF8.self).unicodeScalars {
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

    /// The totals table, a blank line and the events table. Every value from the daemon is
    /// cleaned: run titles, ids and event text are not trusted.
    static func text(
        _ page: AllEventsPage, timeZone: TimeZone, style: TerminalStyle = .plain
    ) -> String {
        var parts: [String] = []
        let totals = page.totals ?? []
        if !totals.isEmpty {
            let rows = totals.map { total -> [String] in
                [
                    ListSupport.cell(total.agentId, limit: 40), String(total.runs),
                    String(total.requests), total.inputTokens.map(String.init) ?? "-",
                    total.outputTokens.map(String.init) ?? "-",
                    total.costUsd.map { String(format: "$%.2f", $0) } ?? "-",
                ]
            }
            parts.append(
                ListSupport.table(
                    [["AGENT", "RUNS", "REQUESTS", "INPUT TOKENS", "OUTPUT TOKENS", "COST"]]
                        + rows, style: style))
        }
        if page.items.isEmpty {
            parts.append(style.empty("No events."))
        } else {
            let rows = page.items.map { item -> [String] in
                [
                    ListSupport.timeText(item.event.ts, timeZone: timeZone),
                    ListSupport.cell(item.agentId, limit: 32),
                    ListSupport.cell(item.projectId, limit: 32),
                    ListSupport.cell(item.title ?? item.event.runId.rawValue, limit: 40),
                    item.event.kind.rawValue,
                    ListSupport.cell(item.event.summary, limit: 80),
                ]
            }
            parts.append(
                ListSupport.table(
                    [["TIME", "AGENT", "PROJECT", "RUN", "KIND", "TEXT"]] + rows, style: style))
        }
        if page.nextCursor != nil {
            parts.append("More events are older; raise --limit or narrow --since to see them.")
        }
        return parts.joined(separator: "\n\n")
    }
}

/// The JSON form of `aviary activity`: the raw values, escaped by the encoder.
struct ActivityJSON: Encodable {
    struct Item: Encodable {
        var ts: EpochMicroseconds
        var runId: String
        var eventId: Int
        var agentId: String
        var projectId: String
        var title: String?
        var kind: String
        var status: String
        var summary: String
    }

    var totals: [AgentTotals]
    var events: [Item]
    var more: Bool

    init(_ page: AllEventsPage) {
        totals = page.totals ?? []
        events = page.items.map {
            Item(
                ts: $0.event.ts, runId: $0.event.runId.rawValue, eventId: $0.event.id,
                agentId: $0.agentId, projectId: $0.projectId, title: $0.title,
                kind: $0.event.kind.rawValue, status: $0.event.status.rawValue,
                summary: $0.event.summary)
        }
        more = page.nextCursor != nil
    }
}
