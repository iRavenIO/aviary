import ArgumentParser
import AviaryKit
import Foundation

/// `aviary context <run>` (plan `docs/plans/context-plan.md`, ruling X9): how full the agent's
/// context is, from the run's events. The numbers come from `ContextReading`.
struct ContextUseCommand: ContextCommand {
    static let configuration = CommandConfiguration(
        commandName: "context",
        abstract: "Show how full a run's context is, its parts, its MCP servers and suggestions.",
        discussion: """
            The tokens are those of the newest main request the agent sent through the \
            gateway. The full mark is the run's compaction size, else the model's window. The \
            warn and act marks are the run's run.context.warnAt and run.context.actAt (default \
            70 and 90); any request of any class counts against them. A compaction is a \
            request of class compaction, or a drop of a main request to under half of the one \
            before, whichever count is higher. The parts are measured in bytes, so their \
            tokens are estimates.

            When the run's auto.context is suggest, the suggestions of the rules follow: what \
            was measured and what each proposes. Nothing is changed by them. The daemon is \
            told that each printed suggestion was shown; when it cannot record that, a note \
            goes to standard error and the exit status stays 0. When auto.context is off, one \
            line says so.

            "aviary context <run> files" lists the files the agent's definition names as its \
            context: for each entry its id, title and state (ok, not there, refused or failed), \
            and for an entry that is ok one line per file with its number, name and size. \
            "aviary context <run> show <entry> [<number>]" prints the start of one of these \
            files (number 0 when left out), at most 256 KiB. When the file is longer, standard \
            error says how much is shown. Control characters other than newline and tab are \
            shown as U+FFFD. The run must be running. With --json the answer is an object.

            "aviary context <run> undo <suggestion id>" undoes a context size that Aviary set \
            at the start of the run (auto.context apply). The setting of the project goes back \
            to suggest. The run keeps its size until it ends. When it was undone before, the \
            answer says so and the exit status is 70.

            When auto.provider is local-model, the model on this Mac orders the suggestions \
            and one line says so. It never changes a run.

            "aviary context <run> export" prints the run's suggestion records as JSON lines \
            (one record per line) to standard output, or with -o to a new file. The records \
            hold the signals as names and numbers, the proposal, the person's choice and the \
            run's outcome; no task text and no answer text. An existing file is never \
            replaced. Records that hold a control character are refused whole and nothing is \
            exported.

            "aviary context <run> compact" and "aviary context <run> clear" ask the daemon to \
            type the agent's own compact or clear command into the agent's terminal, and \
            nothing else. The daemon types it only while the run is Running, no turn is open \
            and no typed input waits unsent in the agent's terminal. When it does \
            not type, its reason is shown and the exit status is 70. With --json the answer is \
            an object with the keys typed and reason.
            """)

    /// What may follow the run id.
    enum Action: String, ExpressibleByArgument, CaseIterable {
        /// Print the run's suggestion records as JSON lines.
        case export
        /// Ask the daemon to type the agent's compact command (amendment C47).
        case compact
        /// Ask the daemon to type the agent's clear command (amendment C47).
        case clear
        /// List the context files the agent's definition names (stage 3, ruling S6).
        case files
        /// Print one of those files (stage 3, rulings S6, S7, S9).
        case show
        /// Undo a size Aviary applied (stage 4, ruling B5).
        case undo
    }

    /// The most event pages read; a daemon that keeps saying "more" cannot hold the command.
    static let maxPages = 1000

    @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"), completion: .runIds)
    var runId: String

    @Argument(
        help: ArgumentHelp(
            "export: print the run's suggestion records as JSON lines. undo: undo an applied "
                + "size. compact or clear: ask the daemon to type the agent's compact or clear command. Default: none, the "
                + "context of the run is shown.",
            valueName: "action"))
    var action: Action?

    @Argument(
        help: ArgumentHelp(
            "With show: the id of the entry, then the number of the file in the entry (default "
                + "0), both as aviary context <run> files lists them. With undo: the id of the "
                + "suggestion.",
            valueName: "entry [number] | suggestion"))
    var rest: [String] = []

    @Option(
        name: [.customShort("o"), .long],
        help: ArgumentHelp(
            "With export: write the records to this new file instead of standard output. An "
                + "existing file is not replaced.",
            valueName: "path"))
    var output: String?

    @Flag(name: .long, help: "Print the result as JSON with stable keys. Default: plain text.")
    var json = false

    func perform(in context: CLIContext) async -> Int32 {
        await perform(in: context, services: .live(context: context))
    }

    func perform(in context: CLIContext, services: RunServices) async -> Int32 {
        if action == .export, json {
            context.printError(
                RunText.prefix + "export always prints JSON lines; leave out --json")
            return ExitStatus.usage
        }
        if action != .show, action != .undo, !rest.isEmpty {
            context.printError(
                RunText.prefix + "only show and undo take words after the action")
            return ExitStatus.usage
        }
        if action != .export, output != nil {
            context.printError(RunText.prefix + "-o is only for export")
            return ExitStatus.usage
        }
        let (made, status) = await SettingsCommand.connect(services, context: context)
        guard let connection = made else { return status }
        defer { connection.close() }
        if action == .export {
            return await ContextExport.perform(
                runId: runId, path: output, connection: connection, context: context)
        }
        if action == .files {
            return await listFiles(connection: connection, context: context)
        }
        if action == .show {
            return await showFile(connection: connection, context: context)
        }
        if action == .undo {
            return await undoSuggestion(connection: connection, context: context)
        }
        if let command = action.flatMap(Self.typedCommand) {
            return await typeCommand(command, connection: connection, context: context)
        }
        var events: [Event] = []
        var runState: RunState?
        do {
            var after = 0
            for _ in 0..<Self.maxPages {
                // The user events give the turns of the suggestion rules, as in the daemon.
                let page = try await connection.events(
                    EventsRequest(
                        runId: runId, afterId: after, limit: EventsRequest.maxLimit,
                        kinds: [.context, .lifecycle, .user, .advisor]))
                events += page.events
                runState = page.state
                guard page.hasMore, page.lastId > after else { break }
                after = page.lastId
            }
        } catch {
            return SettingsCommand.report(
                error, what: "the run's events could not be read.", context: context)
        }
        let settings = await RunContextSettings.read(runId: runId, connection: connection)
        let reading = ContextReading(
            events: events, warnAt: settings.warnAt, actAt: settings.actAt)
        var advice = ContextAdviceView(
            level: settings.level,
            suggestions: settings.level == nil
                ? []
                : ContextAdvice.suggestions(
                    events: events,
                    settings: settings.adviceSettings(reading: reading, state: runState)))
        if advice.suggestions.count > 1,
            let reply = try? await connection.rankAdvice(RankAdviceRequest(runId: runId))
        {
            advice.suggestions = ContextAdviceView.ordered(advice.suggestions, by: reply.order)
            advice.provider = reply.provider
            advice.fellBack = reply.fellBack
        }
        let state = ContextAdviceView.appliedState(events)
        advice.applied = state.applied
        advice.undone = state.undone
        advice.appliedSize = reading.contextSize
        context.print(
            json
                ? Self.json(reading, runId: runId, advice: advice)
                : Self.text(reading, runId: runId) + "\n"
                    + advice.text(runId: SafeText.clean(runId, keepNewlines: false)))
        await advice.reportShown(runId: runId, connection: connection, context: context)
        return ExitStatus.valid
    }

    // MARK: Undo

    /// `undo <suggestion id>` (ruling B5): asks the daemon to undo an applied suggestion. An id
    /// the CLI does not know is refused before any call.
    func undoSuggestion(connection: DaemonConnection, context: CLIContext) async -> Int32 {
        let known = SuggestionID.allCases.filter { !$0.isDaemonAct }.map(\.rawValue)
        guard rest.count == 1, let id = SuggestionID(rawValue: rest[0]), !id.isDaemonAct else {
            context.printError(
                RunText.prefix + "undo needs one suggestion id: aviary context <run> undo "
                    + "<suggestion id>. The ids are " + known.joined(separator: ", ") + ".")
            return ExitStatus.usage
        }
        let reply: UndoAdviceReply
        do {
            reply = try await connection.undoAdvice(
                UndoAdviceRequest(runId: runId, suggestionId: id, domain: .context))
        } catch {
            return SettingsCommand.report(
                error, what: "the suggestion could not be undone.", context: context)
        }
        let status = reply.undone ? ExitStatus.valid : ExitStatus.failure
        if json {
            context.print(ContextUseCommand.jsonObject(["undone": reply.undone]))
        } else if reply.undone {
            context.print(
                "Undone. auto.context is now suggest for this project. This run keeps its size "
                    + "until it ends.")
        } else {
            context.print("Nothing to undo: this was undone before.")
        }
        return status
    }

    static func jsonObject(_ value: [String: Bool]) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    // MARK: Compact and clear

    /// The command an action asks the daemon to type; nil for an action that types nothing.
    static func typedCommand(_ action: Action) -> AviaryKit.ContextCommand? {
        switch action {
        case .export, .files, .show, .undo: nil
        case .compact: .compact
        case .clear: .clear
        }
    }

    /// The JSON answer of `compact` and `clear`. Both keys are always present.
    struct TypedOutput: Encodable {
        var typed: Bool
        var reason: String?

        enum CodingKeys: String, CodingKey { case typed, reason }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(typed, forKey: .typed)
            try c.encode(reason, forKey: .reason)
        }
    }

    /// Asks the daemon to type `command` (amendment C47) and prints its answer. A command the
    /// daemon did not type is a failure, 70, with its reason made safe for the terminal.
    func typeCommand(
        _ command: AviaryKit.ContextCommand, connection: DaemonConnection, context: CLIContext
    ) async -> Int32 {
        let reply: TypeContextCommandReply
        do {
            reply = try await connection.typeContextCommand(
                TypeContextCommandRequest(runId: runId, command: command))
        } catch {
            return SettingsCommand.report(
                error, what: "the daemon could not be asked to type the command.",
                context: context)
        }
        let status = reply.typed ? ExitStatus.valid : ExitStatus.failure
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data =
                (try? encoder.encode(TypedOutput(typed: reply.typed, reason: reply.reason)))
                ?? Data("{}".utf8)
            context.print(String(decoding: data, as: UTF8.self))
            return status
        }
        let run = SafeText.clean(runId, keepNewlines: false)
        if reply.typed {
            context.print(
                "The daemon typed the agent's \(command.rawValue) command into run \(run).")
        } else {
            let reason = reply.reason.map { SafeText.clean($0, keepNewlines: false) }
            context.printError(
                RunText.prefix + "the daemon did not type the \(command.rawValue) command into "
                    + "run \(run): " + (reason ?? "it gave no reason."))
        }
        return status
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
    static func table(_ rows: [[String]]) -> [String] {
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
        /// `auto.context` of the run (`off`, `suggest` or `apply`); null when not known.
        var adviceLevel: String?
        /// The suggestions of the shared rules; empty when `auto.context` is off or not known.
        var suggestions: [ContextAdviceView.Entry]
        /// `rules` or `local-model`, and whether the model gave no order (stage 4, ruling A2).
        var orderedBy: String
        var orderFellBack: Bool
        /// The suggestions Aviary applied and did not undo, and those undone (ruling B4).
        var applied: [String]
        var undone: [String]

        enum CodingKeys: String, CodingKey {
            case runId, hasContext, requests, mainRequests, model, tokens, window, compactAt
            case contextSize, fullMark, percent, warnAt, actAt, passedWarn, passedAct
            case compactions, partsEstimated, parts, fixedOverhead, mcpServers
            case adviceLevel, suggestions, orderedBy, orderFellBack, applied, undone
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
            try c.encode(adviceLevel, forKey: .adviceLevel)
            try c.encode(suggestions, forKey: .suggestions)
            try c.encode(orderedBy, forKey: .orderedBy)
            try c.encode(orderFellBack, forKey: .orderFellBack)
            try c.encode(applied, forKey: .applied)
            try c.encode(undone, forKey: .undone)
        }
    }

    static func output(
        _ reading: ContextReading, runId: String, advice: ContextAdviceView = .unknown
    ) -> Output {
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
            }, adviceLevel: advice.level?.rawValue,
            suggestions: advice.suggestions.map(ContextAdviceView.entry),
            orderedBy: advice.provider.rawValue, orderFellBack: advice.fellBack,
            applied: advice.applied.map(\.rawValue), undone: advice.undone.map(\.rawValue))
    }

    /// Pretty JSON with sorted keys. JSON escapes every control character.
    static func json(
        _ reading: ContextReading, runId: String, advice: ContextAdviceView = .unknown
    ) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(output(reading, runId: runId, advice: advice))
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
