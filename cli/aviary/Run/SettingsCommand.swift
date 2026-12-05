import ArgumentParser
import AviaryKit
import Foundation

/// `aviary settings` (ruling L2): a run's settings, and the ones saved for its project. The
/// daemon answers the rows and checks every save; the CLI shows its refusal as it is.
///
/// The commands take the verb first, as `aviary credential` does: `settings list <run>`,
/// `settings set <run> <key> <value>...`, `settings unset <run> <key>`. `list` is the default,
/// so `aviary settings <run>` lists.
struct SettingsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "settings",
        abstract: "List a run's settings, and save or remove a setting for its project.",
        discussion: """
            Each row shows the key, the value the run started with, the level it came from \
            (Default, Global, Agent, Project or This run) and whether it can be saved for the \
            project. A saved setting is written to the project's file and holds from the next \
            start or Resume, not for the running run.
            A key can be written with or without "run.", such as vm.cpus or run.vm.cpus.
            """,
        subcommands: [List.self, Set.self, Unset.self],
        defaultSubcommand: List.self)

    /// The key as the daemon knows it: `run.` is added when the rest is a known key.
    static func fullKey(_ key: String) -> String {
        if !key.hasPrefix("run."), RunSettingKey(rawValue: "run." + key) != nil {
            return "run." + key
        }
        return key
    }

    /// The level as the run page words it (ruling L1).
    static func levelName(_ level: RunSettingLevel) -> String {
        switch level {
        case .default: "Default"
        case .global: "Global"
        case .agent: "Agent"
        case .project: "Project"
        case .run: "This run"
        }
    }

    /// Connects to the daemon, or prints why it cannot and returns the status.
    static func connect(
        _ services: RunServices, context: CLIContext
    ) async -> (DaemonConnection?, Int32) {
        switch await services.launcher.connect() {
        case .success(let made): return (made, ExitStatus.valid)
        case .failure(let failure):
            context.printError(
                RunText.prefix + "the Aviary daemon is not available: "
                    + SafeText.clean(failure.reason, keepNewlines: false))
            return (nil, RunExit.unavailable)
        }
    }

    /// Prints the daemon's refusal as it is, made safe for the terminal, and returns the status.
    static func report(_ error: any Error, what: String, context: CLIContext) -> Int32 {
        if let error = error as? AviaryError {
            context.printError(RunText.prefix + SafeText.block(error.description, indent: "  "))
            return RunExit.status(for: error)
        }
        context.printError(RunText.prefix + what)
        return ExitStatus.failure
    }

    struct List: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "List a run's settings: key, value, level and whether it can be saved.")

        @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"), completion: .runIds)
        var runId: String

        @Flag(
            name: .long,
            help: "Print the rows as JSON, with the project file's values too. Default: a table."
        )
        var json = false

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: RunServices) async -> Int32 {
            let (made, status) = await SettingsCommand.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let reply = try await connection.runSettings(RunSettingsRequest(runId: runId))
                context.print(json ? Self.json(reply.rows) : Self.table(reply.rows))
                return ExitStatus.valid
            } catch {
                return SettingsCommand.report(
                    error, what: "the settings could not be read.", context: context)
            }
        }

        /// One line per row. Every field is cleaned: the daemon's text is not trusted.
        static func table(_ rows: [RunSettingRow]) -> String {
            guard !rows.isEmpty else { return "No settings." }
            func cell(_ text: String) -> String { SafeText.clean(text, keepNewlines: false) }
            let lines = rows.map { row -> [String] in
                // An empty list (such as blocked countries lifted) differs from no value.
                let value =
                    row.values == []
                    ? "(empty list)" : row.values.map { $0.joined(separator: ", ") } ?? row.value
                return [
                    cell(row.key), cell(value ?? "-"), SettingsCommand.levelName(row.level),
                    cell(Self.accepts(row.limits)), row.savable ? "yes" : "no",
                ]
            }
            let all = [["KEY", "VALUE", "LEVEL", "ACCEPTS", "SAVABLE"]] + lines
            let widths = (0..<5).map { column in all.map { $0[column].count }.max() ?? 0 }
            return all.map { line in
                zip(line, widths).enumerated().map { index, pair in
                    index == 4
                        ? pair.0 : pair.0.padding(toLength: pair.1, withPad: " ", startingAt: 0)
                }.joined(separator: "  ")
            }.joined(separator: "\n")
        }

        /// What a row's limits accept, in words, as the daemon gives them (protocol 18), such
        /// as "auto, 100000 to 1000000" or "notify (compact, pause: not in this version)"; "-"
        /// for a key without fixed limits.
        static func accepts(_ limits: RunSettingLimits?) -> String {
            guard let limits else { return "-" }
            let unavailable = limits.unavailable ?? []
            var parts = (limits.choices ?? []).filter { !unavailable.contains($0) }
            switch (limits.minimum, limits.maximum) {
            case (let low?, let high?): parts.append("\(low) to \(high)")
            case (let low?, nil): parts.append("\(low) or more")
            case (nil, let high?): parts.append("at most \(high)")
            case (nil, nil): break
            }
            var text = parts.isEmpty ? "-" : parts.joined(separator: ", ")
            if !unavailable.isEmpty {
                text += " (" + unavailable.joined(separator: ", ") + ": not in this version)"
            }
            return text
        }

        /// The rows as pretty JSON with sorted keys. JSON escapes every control character.
        static func json(_ rows: [RunSettingRow]) -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(rows) else { return "[]" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    struct Set: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Save a setting in the run's project file. It holds from the next start.",
            discussion: """
                A list key takes one or more values; any other key takes one value. A relative \
                folder of run.filesystem.volumes starts at the current folder. The keys and what \
                they accept: \(RunSettingKey.helpList()). For run.network.blockCountries the \
                value none alone saves an empty list, so no country is blocked for the project \
                and the default KP is lifted; for run.agent.mcp.allow it saves an empty list, \
                so the agent loads no MCP server. unset removes the key, so the default applies \
                again. At the act mark (run.context.atAct, amendments C45 and C47) Aviary tells \
                you, types the agent's compact command, or pauses the run. `aviary settings \
                list` shows what each key accepts. The daemon checks the key and the values \
                before it changes the file, and its refusal is shown as it is.
                """)

        /// The word that saves an empty `run.network.blockCountries` (ruling M4), as
        /// `aviary run --block-country none` does for one run.
        static let noCountry = RunCommand.noCountry

        @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"), completion: .runIds)
        var runId: String

        @Argument(
            help: ArgumentHelp(
                "The key, such as vm.cpus, agent.model or filesystem.volumes. `aviary settings "
                    + "list` shows which keys can be saved.",
                valueName: "key"),
            completion: .settingKeys)
        var key: String

        @Argument(
            help: ArgumentHelp(
                "The value. A list key takes one or more values. Left out at a terminal, a key "
                    + "with a fixed list of values asks which.",
                valueName: "value"))
        var values: [String] = []

        static func valueQuestion(_ key: String) -> String {
            "Which value for " + SafeText.clean(key, keepNewlines: false) + "?"
        }

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: RunServices) async -> Int32 {
            guard values.isEmpty else { return await save(in: context, services: services) }
            let full = SettingsCommand.fullKey(key)
            guard context.formsAllowed else {
                context.printError(
                    "aviary: " + SafeText.clean(full, keepNewlines: false) + " needs a value; "
                        + "give it after the key")
                return ExitStatus.usage
            }
            // The form: the values the daemon lists for the key, when the list is fixed.
            let (made, status) = await SettingsCommand.connect(services, context: context)
            guard let connection = made else { return status }
            let rows: [RunSettingRow]
            do {
                rows = try await connection.runSettings(RunSettingsRequest(runId: runId)).rows
                connection.close()
            } catch {
                connection.close()
                return SettingsCommand.report(
                    error, what: "the settings could not be read.", context: context)
            }
            let row = rows.first { $0.key == full }
            let unavailable = Swift.Set(row?.limits?.unavailable ?? [])
            let choices = (row?.limits?.choices ?? []).filter { !unavailable.contains($0) }
            // A fixed list: words only, no number range beside them.
            guard let row, !(RunSettingKey(rawValue: full)?.isList ?? false), !choices.isEmpty,
                row.limits?.minimum == nil, row.limits?.maximum == nil
            else {
                context.printError(
                    "aviary: " + SafeText.clean(full, keepNewlines: false) + " has no fixed list "
                        + "of values; give the value after the key")
                return ExitStatus.usage
            }
            let start = row.value.flatMap { choices.firstIndex(of: $0) } ?? 0
            switch Forms.choose(
                Self.valueQuestion(full), titles: choices, selected: start, context: context)
            {
            case .picked(let index) where choices.indices.contains(index):
                var chosen = self
                chosen.values = [choices[index]]
                return await chosen.save(in: context, services: services)
            case .picked, .left, nil:
                context.printError("aviary: no value was chosen; nothing was saved")
                return ExitStatus.usage
            }
        }

        private func save(in context: CLIContext, services: RunServices) async -> Int32 {
            let full = SettingsCommand.fullKey(key)
            let known = RunSettingKey(rawValue: full)
            let isList = known?.isList ?? false
            if !isList, values.count != 1 {
                context.printError(
                    "aviary: " + SafeText.clean(full, keepNewlines: false) + " takes one value, "
                        + "not \(values.count)")
                return ExitStatus.usage
            }
            let keepsEmpty = known?.keepsEmptyList ?? false
            if keepsEmpty, values.count > 1, values.contains(Self.noCountry) {
                context.printError(
                    "aviary: " + Self.noCountry + " must be the only value of "
                        + SafeText.clean(full, keepNewlines: false))
                return ExitStatus.usage
            }
            var request = SetProjectSettingRequest(runId: runId, key: full)
            if keepsEmpty, values == [Self.noCountry] {
                request.values = []
            } else if isList {
                request.values =
                    known == .filesystemVolumes ? values.map { context.absolutePath($0) } : values
            } else {
                request.value = values[0]
            }
            let (made, status) = await SettingsCommand.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let reply = try await connection.setProjectSetting(request)
                var saved = reply.values.map { $0.joined(separator: ", ") } ?? reply.value ?? ""
                if reply.values == [] { saved = "(empty list)" }
                context.print(
                    "Saved " + SafeText.clean(reply.key, keepNewlines: false) + " = "
                        + SafeText.clean(saved, keepNewlines: false)
                        + " for the project. It holds from the next start or Resume.")
                return ExitStatus.valid
            } catch {
                return SettingsCommand.report(
                    error, what: "the setting could not be saved.", context: context)
            }
        }
    }

    struct Unset: ContextCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a setting from the run's project file. It holds from the next start.")

        @Argument(help: ArgumentHelp("The id of the run.", valueName: "run"), completion: .runIds)
        var runId: String

        @Argument(
            help: ArgumentHelp(
                "The key, such as vm.cpus. The level below the project applies again.",
                valueName: "key"),
            completion: .settingKeys)
        var key: String

        func perform(in context: CLIContext) async -> Int32 {
            await perform(in: context, services: .live(context: context))
        }

        func perform(in context: CLIContext, services: RunServices) async -> Int32 {
            let request = SetProjectSettingRequest(runId: runId, key: SettingsCommand.fullKey(key))
            let (made, status) = await SettingsCommand.connect(services, context: context)
            guard let connection = made else { return status }
            defer { connection.close() }
            do {
                let reply = try await connection.setProjectSetting(request)
                context.print(
                    "Removed " + SafeText.clean(reply.key, keepNewlines: false)
                        + " from the project file. It holds from the next start or Resume.")
                return ExitStatus.valid
            } catch {
                return SettingsCommand.report(
                    error, what: "the setting could not be removed.", context: context)
            }
        }
    }
}
