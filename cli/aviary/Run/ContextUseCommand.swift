import ArgumentParser
import AviaryKit
import Foundation

/// `aviary context <run>` (plan `docs/plans/context-plan.md`, ruling X9): how full the agent's
/// context is, from the run's events. The numbers come from `ContextReading`.
struct ContextUseCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "context",
        abstract: "Show how full a run's context is, its parts and its MCP servers.",
        discussion: """
            The tokens are those of the newest main request the agent sent through the \
            gateway. The full mark is the run's compaction size, else the model's window. The \
            warn and act marks are the run's run.context.warnAt and run.context.actAt (default \
            70 and 90); any request of any class counts against them. A compaction is a \
            request of class compaction, or a drop of more than half between two main \
            requests. The parts are measured in bytes, so their tokens are estimates.
            """)

    /// The most event pages read; a daemon that keeps saying "more" cannot hold the command.
    static let maxPages = 1000

    @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"))
    var runId: String

    @Flag(name: .long, help: "Print the result as JSON with stable keys. Default: plain text.")
    var json = false

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        let (made, status) = await SettingsCommand.connect(services, context: context)
        guard let connection = made else { return status }
        defer { connection.close() }
        var events: [Event] = []
        do {
            var after = 0
            for _ in 0..<Self.maxPages {
                let page = try await connection.events(
                    EventsRequest(
                        runId: runId, afterId: after, limit: EventsRequest.maxLimit,
                        kinds: [.context, .lifecycle]))
                events += page.events
                guard page.hasMore, page.lastId > after else { break }
                after = page.lastId
            }
        } catch {
            return SettingsCommand.report(
                error, what: "the run's events could not be read.", context: context)
        }
        let marks = await Self.marks(runId: runId, connection: connection)
        let reading = ContextReading(events: events, warnAt: marks.warnAt, actAt: marks.actAt)
        context.print(json ? Self.json(reading, runId: runId) : Self.text(reading, runId: runId))
        return ExitStatus.valid
    }

    /// The run's warn and act marks from its settings, else the defaults. A daemon that cannot
    /// say leaves the defaults: the marks only colour the result.
    static func marks(
        runId: String, connection: DaemonConnection
    ) async -> (warnAt: Int, actAt: Int) {
        var warnAt = ContextReading.defaultWarnAt
        var actAt = ContextReading.defaultActAt
        guard let reply = try? await connection.runSettings(RunSettingsRequest(runId: runId))
        else { return (warnAt, actAt) }
        for row in reply.rows {
            guard let text = row.value, let value = Int(text), (0...100).contains(value) else {
                continue
            }
            if row.key == RunSettingKey.contextWarnAt.rawValue { warnAt = value }
            if row.key == RunSettingKey.contextActAt.rawValue { actAt = value }
        }
        return (warnAt, actAt)
    }

    // MARK: Plain text

    /// The words of each part, in the order of `ContextReading.partKeys`.
    static let partTitles: [String: String] = [
        "systemPrompt": "System prompt", "toolDefinitions": "Tool definitions",
        "mcpToolDefinitions": "MCP tool definitions", "userText": "Your messages",
        "agentText": "Agent's messages", "toolCalls": "Tool calls", "toolResults": "Tool results",
        "reminders": "Reminders", "other": "Other blocks",
    ]

    /// The result as lines of plain text. Every text from the events is cleaned.
    static func text(_ reading: ContextReading, runId: String) -> String {
        let run = SafeText.clean(runId, keepNewlines: false)
        guard reading.requests > 0 else {
            return "Run \(run) has no context events: no model call of the agent was recorded "
                + "through the gateway."
        }
        var lines = ["Context of run \(run)"]
        if let model = reading.model {
            lines.append("Model: " + SafeText.clean(model, keepNewlines: false))
        }
        if let tokens = reading.tokens {
            var line = "Tokens: \(number(tokens))"
            if let mark = reading.fullMark {
                let what = reading.compactAt.map { $0 > 0 } == true ? "compaction size" : "window"
                line += " of \(number(mark)) (\(reading.percent ?? 0)%, the \(what))"
            }
            lines.append(line)
        } else {
            lines.append("Tokens: not reported by the newest main request")
        }
        if let window = reading.window, reading.compactAt != nil {
            lines.append("Window: \(number(window))")
        }
        if let size = reading.contextSize {
            lines.append("Context size setting: " + SafeText.clean(size, keepNewlines: false))
        }
        func passed(_ flag: Bool) -> String { flag ? "passed" : "not passed" }
        lines.append(
            "Marks: warn at \(reading.warnAt)% (\(passed(reading.passedWarn))), act at "
                + "\(reading.actAt)% (\(passed(reading.passedAct))), over every request")
        lines.append(
            "Requests: \(reading.requests), of which \(reading.mainRequests) main. "
                + "Compactions seen: \(reading.compactions)")
        if let fixed = reading.fixedOverhead {
            lines.append(
                "Fixed overhead: about \(number(fixed.tokens)) tokens (\(fixed.percent)%). Paid "
                    + "on every request. The rest grows with the conversation.")
        }
        if reading.parts.isEmpty {
            lines.append("Parts: not reported (an older run, or no sizes)")
        } else {
            lines.append("Parts (estimated from bytes):")
            let rows = reading.parts.map { part in
                [
                    partTitles[part.name] ?? part.name, "about \(number(part.tokens)) tokens",
                    "\(part.percent)%", "\(number(part.bytes)) bytes",
                ]
            }
            lines += table(rows).map { "  " + $0 }
        }
        if reading.mcpServers.isEmpty {
            lines.append("MCP servers: none reported")
        } else {
            lines.append("MCP servers:")
            let rows = reading.mcpServers.map { server in
                [
                    SafeText.clean(server.server, keepNewlines: false),
                    "\(server.tools) " + (server.tools == 1 ? "tool" : "tools"),
                    "\(number(server.bytes)) bytes",
                ]
            }
            lines += table(rows).map { "  " + $0 }
        }
        return lines.joined(separator: "\n")
    }

    /// Columns padded to their widest cell, the last one left as it is.
    private static func table(_ rows: [[String]]) -> [String] {
        let columns = rows.first?.count ?? 0
        let widths = (0..<columns).map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            zip(row, widths).enumerated().map { index, pair in
                index == columns - 1
                    ? pair.0 : pair.0.padding(toLength: pair.1, withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }
    }

    /// A whole number with a comma every three digits, the same in every locale.
    static func number(_ value: Int64) -> String {
        let digits = String(value.magnitude)
        var out = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return value < 0 ? "-" + out : out
    }

    // MARK: JSON

    /// The JSON form. Every key is always present; a value not known is null.
    struct Output: Encodable {
        struct Part: Encodable {
            var name: String
            var bytes: Int64
            var percent: Int
            var tokens: Int64
        }
        struct Server: Encodable {
            var server: String
            var tools: Int64
            var bytes: Int64
        }
        var runId: String
        var hasContext: Bool
        var requests: Int
        var mainRequests: Int
        var model: String?
        var tokens: Int64?
        var window: Int64?
        var compactAt: Int64?
        var contextSize: String?
        var fullMark: Int64?
        var percent: Int?
        var warnAt: Int
        var actAt: Int
        var passedWarn: Bool
        var passedAct: Bool
        var compactions: Int
        var partsEstimated: Bool
        var parts: [Part]
        var fixedOverhead: Part?
        var mcpServers: [Server]

        enum CodingKeys: String, CodingKey {
            case runId, hasContext, requests, mainRequests, model, tokens, window, compactAt
            case contextSize, fullMark, percent, warnAt, actAt, passedWarn, passedAct
            case compactions, partsEstimated, parts, fixedOverhead, mcpServers
        }

        /// Encodes nil as null, so the keys never change.
        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(runId, forKey: .runId)
            try c.encode(hasContext, forKey: .hasContext)
            try c.encode(requests, forKey: .requests)
            try c.encode(mainRequests, forKey: .mainRequests)
            try c.encode(model, forKey: .model)
            try c.encode(tokens, forKey: .tokens)
            try c.encode(window, forKey: .window)
            try c.encode(compactAt, forKey: .compactAt)
            try c.encode(contextSize, forKey: .contextSize)
            try c.encode(fullMark, forKey: .fullMark)
            try c.encode(percent, forKey: .percent)
            try c.encode(warnAt, forKey: .warnAt)
            try c.encode(actAt, forKey: .actAt)
            try c.encode(passedWarn, forKey: .passedWarn)
            try c.encode(passedAct, forKey: .passedAct)
            try c.encode(compactions, forKey: .compactions)
            try c.encode(partsEstimated, forKey: .partsEstimated)
            try c.encode(parts, forKey: .parts)
            try c.encode(fixedOverhead, forKey: .fixedOverhead)
            try c.encode(mcpServers, forKey: .mcpServers)
        }
    }

    static func output(_ reading: ContextReading, runId: String) -> Output {
        func part(_ part: ContextReading.Part) -> Output.Part {
            Output.Part(
                name: part.name, bytes: part.bytes, percent: part.percent, tokens: part.tokens)
        }
        return Output(
            runId: runId, hasContext: reading.requests > 0, requests: reading.requests,
            mainRequests: reading.mainRequests, model: reading.model, tokens: reading.tokens,
            window: reading.window, compactAt: reading.compactAt,
            contextSize: reading.contextSize, fullMark: reading.fullMark,
            percent: reading.percent, warnAt: reading.warnAt, actAt: reading.actAt,
            passedWarn: reading.passedWarn, passedAct: reading.passedAct,
            compactions: reading.compactions, partsEstimated: true,
            parts: reading.parts.map(part), fixedOverhead: reading.fixedOverhead.map(part),
            mcpServers: reading.mcpServers.map {
                Output.Server(server: $0.server, tools: $0.tools, bytes: $0.bytes)
            })
    }

    /// Pretty JSON with sorted keys. JSON escapes every control character.
    static func json(_ reading: ContextReading, runId: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(output(reading, runId: runId)) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
