import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryRuns
import Foundation
import Synchronization

// The run's Settings tab (rulings L1, L2, amendment C37): the rows of one run and the save of
// one key of a fixed list in the run's project file. A save never changes a running run.

extension LiveAllowRules {
    /// The rows of the Settings tab, in the order of `RunSettingKey.allCases`. The value and
    /// its level come from what the run stored at its start (its effective configuration and
    /// the resolver's record of origins); the project value from the project file as it is now.
    func runSettings(run: Run) async throws(AviaryError) -> RunSettingsReply {
        var projectText: (text: String, url: URL)?
        if let path = root.projectFilePath(id: run.projectId),
            let file = try? await store.read(path: path), file.diagnostics.isEmpty
        {
            projectText = (file.text, URL(fileURLWithPath: path))
        }
        let agent = agentOptions(run.agentId)
        let rows = RunSettingKey.allCases.map { key in
            var row = ProjectSettingRows.row(key, run: run)
            row.limits = ProjectSettingRows.limits(key, agent: agent)
            if key == .agentSignIn {
                // Wave 14 ruling N6: the ways of the run's agent, in the definition's order.
                row.limits = RunSettingLimits(choices: agentSignInWays(run.agentId))
            }
            if key.isSavable, let projectText {
                let steps = key.rawValue.split(separator: ".").map(String.init)
                let node = AgentPermissionFile.node(
                    keys: steps, in: projectText.text, url: projectText.url)
                if let node {
                    let shown = ProjectSettingRows.text(of: node)
                    row.projectValue = shown.value
                    row.projectValues = shown.values
                }
            }
            return row
        }
        return RunSettingsReply(runId: run.id.rawValue, rows: rows)
    }

    /// Saves one key in the run's project file (ruling L2). The key must be one of
    /// `RunSettingKey.savable` and have level P in the schema; the value is checked by form,
    /// then by the schema and the meaning checks on the edited text, before the file is
    /// written. A nil or empty value removes the key. Messages name the key, never the value.
    func setProjectSetting(_ request: SetProjectSettingRequest, run: Run)
        async throws(AviaryError) -> SetProjectSettingReply
    {
        let key = try ProjectSettingInput.savableKey(request.key)
        let value = try ProjectSettingInput.scalar(
            key: key, value: request.value, values: request.values,
            agent: agentOptions(run.agentId))
        if key == .vmProfile, case .string(let name)? = value {
            try ProjectSettingInput.checkProfile(name, run: run)
        }
        if key == .agentSignIn, case .string(let way)? = value {
            try ProjectSettingInput.checkSignIn(way, ways: agentSignInWays(run.agentId))
        }
        if key == .agentHookSet, case .string(let name)? = value {
            try ProjectSettingInput.checkHookSet(name, sets: agentHookSets(run.agentId))
        }
        let steps = key.rawValue.split(separator: ".").map(String.init)
        await gate.acquire()
        defer { gate.release() }
        guard let path = root.projectFilePath(id: run.projectId) else {
            throw AviaryError(.invalidState, message: "The run has no project file.")
        }
        let file = try await store.read(path: path)
        guard file.diagnostics.isEmpty else {
            throw AviaryError(
                .configInvalid,
                message: "The project file has problems, so \(key.rawValue) was not saved. Fix "
                    + "the file first.")
        }
        let text = try AgentPermissionFile.setting(
            keys: steps, to: value, in: file.text, path: path)
        if key == .contextWarnAt || key == .contextActAt {
            // Amendment C45: the act mark stays above the warn mark, whichever is written and
            // in either order, against the other mark the next start would use.
            let globalPath = root.globalFilePath
            let global = (try? await store.read(path: globalPath)).map {
                (text: $0.text, url: URL(fileURLWithPath: globalPath))
            }
            try ProjectSettingInput.checkMarks(
                key: key, text: text, url: URL(fileURLWithPath: path), global: global)
        }
        let reply = ProjectSettingInput.reply(run: run, key: key, value: value)
        // The value the file already has: no write and no event (review L3).
        if text == file.text { return reply }
        // The diagnostics may quote the value, so only the key is named.
        let invalid = AviaryError(
            .configInvalid,
            message: "\(key.rawValue) was not saved: the value is not valid for this key.")
        let problems = try await store.validate(path: path, text: text)
        guard problems.isEmpty else { throw invalid }
        do {
            _ = try await store.save(path: path, text: text, baseHash: file.hash)
        } catch let error where error.code == .configInvalid {
            // The save checks again against the other files as they are then (review L5).
            throw invalid
        }
        await writeEvent(
            run: run.id, summary: "Project setting \(key.rawValue) saved, from the next start",
            attrs: [
                "note": .string("project-setting-changed"), "key": .string(key.rawValue),
                "removed": .bool(value == nil),
            ])
        return reply
    }
}

/// The checks of `setProjectSetting`'s input, before any file is read.
enum ProjectSettingInput {
    static let unsavable = "This setting cannot be saved for the project."

    /// The country table a saved or requested `blockCountries` is checked against (ruling M4,
    /// review 2, M-2): the one a run start reads. Tests point it at the repository's copy.
    static let countryTable = Mutex<URL>(LiveRunGateways.bundledCountryTable)

    /// The key, when it is one of the fixed list and the schema gives it level P.
    static func savableKey(
        _ raw: String, table: [ConfigKeyInfo] = ConfigKeyTable.keys(for: .project)
    ) throws(AviaryError) -> RunSettingKey {
        guard raw.utf8.count <= ProjectSettingLimits.maxKeyBytes,
            let key = RunSettingKey(rawValue: raw), key.isSavable,
            table.contains(where: { $0.path == key.rawValue && $0.levels.contains(.project) })
        else {
            throw AviaryError(.invalidState, message: unsavable)
        }
        return key
    }

    /// The value to write, or nil to remove the key. Checks the form only; the schema and the
    /// meaning checks run on the edited text.
    static func scalar(
        key: RunSettingKey, value: String?, values: [String]?, agent: AgentModelOptions
    ) throws(AviaryError) -> AgentPermissionFile.Scalar? {
        func refuse() -> AviaryError {
            AviaryError(
                .invalidState, message: "\(key.rawValue) was not saved: the value is not valid.")
        }
        if key.isList {
            guard value == nil || value?.isEmpty == true else { throw refuse() }
            guard let values else { return nil }
            // Protocol 17: an empty list lifts the default of a key that replaces the lower
            // levels (`blockCountries`, ruling M4), so it is written; so is an empty MCP
            // allowlist, which means no server (protocol 20, amendment C46). For the other
            // keys it removes the key, as before.
            if values.isEmpty { return key.keepsEmptyList ? .list([]) : nil }
            if let problem = listProblem(key: key, values: values) {
                throw AviaryError(
                    .invalidState, message: "\(key.rawValue) was not saved: \(problem)")
            }
            return .list(values)
        }
        guard values == nil else { throw refuse() }
        guard let value, !value.isEmpty else { return nil }
        // No control-character check here: each key's own allow-list below is stricter (review
        // M1), and `AgentPermissionFile.Scalar.quoted` refuses control characters for any
        // string it writes.
        guard value.utf8.count <= ProjectSettingLimits.maxValueBytes else { throw refuse() }
        switch key {
        case .vmCpus:
            // Spec is silent on an upper bound: 1024 keeps the number small and the schema
            // checks the rest.
            guard value.count <= 4, value.allSatisfy({ $0.isASCII && $0.isNumber }),
                let number = Int(value), (1...1024).contains(number)
            else { throw refuse() }
            return .int(number)
        case .agentModel:
            guard agent.takesModel, AgentModelValue.isValid(value) else { throw refuse() }
        case .agentEffort:
            guard agent.takesEffort, AgentModelValue.isValid(value),
                agent.effortLevels.contains(value)
            else { throw refuse() }
        case .contextSize:
            return try contextSize(value, agent: agent)
        case .contextWarnAt, .contextActAt:
            let range =
                key == .contextWarnAt
                ? ProjectSettingLimits.contextWarnAtRange : ProjectSettingLimits.contextActAtRange
            guard value.count <= 2, value.allSatisfy({ $0.isASCII && $0.isNumber }),
                let number = Int(value), range.contains(number)
            else {
                throw AviaryError(
                    .invalidState,
                    message: "\(key.rawValue) was not saved: it must be a whole number from "
                        + "\(range.lowerBound) to \(range.upperBound).")
            }
            return .int(number)
        case .contextAtAct, .autoContext, .autoMemory, .autoModel, .autoProvider:
            guard let choices = ProjectSettingRows.choices(key), choices.contains(value) else {
                throw refuse()
            }
            if let rule = gate(key, value) {
                throw AviaryError(
                    .invalidState,
                    message: "\(key.rawValue) was not saved: \(value) is "
                        + "\(VersionGate.notAvailable) (\(rule.feature)); \(rule.instead).")
            }
            return .string(value)
        case .agentSignIn:
            // Wave 14 ruling N6: the form of a way id; `checkSignIn` checks it against the
            // agent's definition.
            guard value.utf8.count <= 32,
                value.unicodeScalars.allSatisfy({
                    $0.isASCII
                        && (CharacterSet.lowercaseLetters.contains($0)
                            || CharacterSet.decimalDigits.contains($0) || $0 == "-")
                })
            else { throw refuse() }
        case .agentHookSet:
            // The form of a name; `checkHookSet` checks it against the agent's definition.
            guard AgentModelValue.isValid(value) else { throw refuse() }
        case .vmProfile, .vmMemory, .networkMode:
            // Letters, digits, '-' and one space before a unit: no quote, colon or '#'. The
            // schema decides the rest.
            guard
                value.unicodeScalars.allSatisfy({
                    $0.isASCII
                        && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == " ")
                })
            else { throw refuse() }
        default:
            throw AviaryError(.invalidState, message: unsavable)
        }
        return .string(value)
    }

    /// The first problem of a list value, as a plain sentence that names the entry by its
    /// place (1 is the first); nil when the list is sound. Each list key has its own form
    /// (wave 13 ruling M8). The schema and the meaning checks of the file check again on the
    /// edited text. With `quoting`, as for a start request whose sender sees the reply, the
    /// entry is quoted too (escaped), unless it holds a control or format character.
    ///
    /// A `blockCountries` code must be one the country table knows (ruling M4); the table is
    /// read only for a list that is not empty, from `table` or else `countryTable`. When it is
    /// missing the list is refused: a code that cannot be checked is not taken.
    static func listProblem(
        key: RunSettingKey, values: [String], quoting: Bool = false, table: URL? = nil
    ) -> String? {
        let limit: Int
        switch key {
        case .filesystemVolumes: limit = ProjectSettingLimits.maxVolumes
        case .ports: limit = PortChecks.maxCount
        case .networkBlockAddresses: limit = FirewallChecks.maxAddresses
        case .networkBlockCountries: limit = FirewallChecks.maxCountries
        case .networkDeny, .networkTLSPassthrough: limit = ProjectSettingLimits.maxHostPatterns
        case .agentMcpAllow: limit = McpChecks.maxCount
        default: return "the value is not valid."
        }
        guard values.count <= limit else {
            return "the list has \(values.count) entries; at most \(limit) are allowed."
        }
        var macPorts: Set<Int> = []
        for (index, entry) in values.enumerated() {
            var place = "entry \(index + 1)"
            if ProjectSettingLimits.hasControl(entry) {
                return "\(place) holds a control or format character."
            }
            if quoting {
                place += " (\(String(entry.prefix(80)).debugDescription))"
            }
            switch key {
            case .filesystemVolumes:
                guard ProjectSettingLimits.isVolumeForm(entry) else {
                    return "\(place) is not an absolute path of the Mac."
                }
            case .ports:
                guard entry.utf8.count <= ProjectSettingLimits.maxEntryBytes,
                    PortChecks.entryProblem(entry) == nil, let mapping = PortChecks.parse(entry)
                else {
                    return "\(place) is not a port of 1024 or more on the Mac, such as 3000 or "
                        + "8080:3000."
                }
                guard macPorts.insert(mapping.macPort).inserted else {
                    return "\(place) uses Mac port \(mapping.macPort) a second time."
                }
            case .networkBlockAddresses:
                guard entry.utf8.count <= ProjectSettingLimits.maxEntryBytes else {
                    return "\(place) is not an IP address or an address range."
                }
                let host = String(entry.prefix { $0 != "/" })
                if FirewallChecks.hasLeadingZeroPart(host) {
                    // Review 2, L-5.
                    return "\(place) has a part of an IPv4 address with a leading zero, which "
                        + "some tools read as octal. Write 10.0.0.1, not 010.0.0.1."
                }
                if let length = entry.split(separator: "/").dropFirst().first.flatMap({ Int($0) }),
                    FirewallChecks.isIPv6(host),
                    FirewallChecks.cutsTheMappedRange(host, length: length)
                {
                    // Review 2, L-2.
                    return "\(place) starts or ends inside the IPv4-mapped range ::ffff:0:0/96, "
                        + "which Aviary checks as IPv4. Block the IPv4 part as IPv4 addresses, "
                        + "and use an IPv6 range that holds all of ::ffff:0:0/96 or none of it."
                }
                guard FirewallChecks.addressProblem(entry) == nil else {
                    return "\(place) is not an IP address or an address range."
                }
            case .networkBlockCountries:
                guard FirewallChecks.countryProblem(entry) == nil else {
                    return "\(place) is not a country code of two upper-case letters."
                }
            case .agentMcpAllow:
                guard McpChecks.isValidName(entry) else {
                    return "\(place) is not an MCP server name of 1 to \(McpChecks.maxNameBytes) "
                        + "ASCII letters, digits, '-' and '_'."
                }
            default:
                guard ProjectSettingLimits.isHostPatternForm(entry) else {
                    return "\(place) is not a host such as api.example.com or *.example.com."
                }
                if key == .networkTLSPassthrough, BypassList.isTooWide(entry) {
                    // Review 3, A-L4. Allow and deny keep accepting such a pattern.
                    return "\(place) would turn inspection off for every name under a public "
                        + "suffix. Name a base of two labels or more, such as *.example.com."
                }
            }
        }
        guard Set(values).count == values.count else { return "an entry is there twice." }
        if key == .networkBlockCountries, !values.isEmpty {
            let url = table ?? countryTable.withLock { $0 }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                let geo = GeoTable(data: data)
            else {
                return "the country table of Aviary is missing or cannot be read, so the "
                    + "country codes cannot be checked. Reinstall Aviary, or save an empty list "
                    + "to block no country."
            }
            for (index, entry) in values.enumerated() where !geo.isKnown(code: entry) {
                var place = "entry \(index + 1)"
                if quoting { place += " (\(entry.debugDescription))" }
                return "\(place) is a country code the country table (\(geo.label)) does not "
                    + "know. Use a two-letter ISO 3166 code such as KP."
            }
        }
        return nil
    }

    /// `run.context.size` (amendment C45): `auto`, or a number that passes the configuration's
    /// own check and lies in the agent definition's `context.sizeRange`. An agent whose
    /// definition names no `sizeArgs` takes `auto` only. The number is written as the string
    /// the daemon formats, so the file holds no text of the request.
    static func contextSize(_ value: String, agent: AgentModelOptions) throws(AviaryError)
        -> AgentPermissionFile.Scalar
    {
        let key = RunSettingKey.contextSize.rawValue
        if value == ContextChecks.auto { return .string(ContextChecks.auto) }
        guard ContextChecks.sizeProblem(value) == nil, let tokens = ContextChecks.tokens(value)
        else {
            throw AviaryError(
                .invalidState,
                message: "\(key) was not saved: write auto, or a number of tokens from "
                    + "\(ContextChecks.minimumSize) to \(ContextChecks.maximumSize).")
        }
        guard let range = agent.contextSizeRange else {
            throw AviaryError(
                .invalidState,
                message: "\(key) was not saved: this agent has no context size setting. Use "
                    + "auto, or remove it.")
        }
        guard range.contains(tokens) else {
            throw AviaryError(
                .invalidState,
                message: "\(key) was not saved: this agent takes \(range.lowerBound) to "
                    + "\(range.upperBound) tokens.")
        }
        return .string(String(tokens))
    }

    /// The row of the version gate that refuses `value` for `key` in a project file, if any:
    /// the configuration's own table (amendment C45).
    static func gate(_ key: RunSettingKey, _ value: String) -> VersionGate.Rule? {
        VersionGate.rules.first {
            $0.path == key.rawValue && $0.kinds.contains(.project)
                && $0.condition == .equals(.string(value))
        }
    }

    /// The defaults of the two marks (schema, amendment C45).
    static let warnAtDefault = 70
    static let actAtDefault = 90

    /// Refuses an edited project text whose act mark would not be above its warn mark. Each
    /// mark is folded as the next start folds it (review L2): the edited Project text, then the
    /// Global file as it is on disk now, then the default. Only Global and Project may set the
    /// marks (C45), so no other level counts.
    static func checkMarks(
        key: RunSettingKey, text: String, url: URL, global: (text: String, url: URL)?
    ) throws(AviaryError) {
        func mark(_ name: String, default fallback: Int) -> Int {
            let keys = ["run", "context", name]
            if let number = AgentPermissionFile.node(keys: keys, in: text, url: url)?.wholeNumber {
                return number
            }
            if let global,
                let number = AgentPermissionFile.node(keys: keys, in: global.text, url: global.url)?
                    .wholeNumber
            {
                return number
            }
            return fallback
        }
        let warn = mark("warnAt", default: warnAtDefault)
        let act = mark("actAt", default: actAtDefault)
        guard act > warn else {
            throw AviaryError(
                .invalidState,
                message: "\(key.rawValue) was not saved: run.context.actAt would be \(act), which "
                    + "is not above run.context.warnAt, which would be \(warn). Set actAt above "
                    + "warnAt.")
        }
    }

    /// Spec is silent: a profile may be defined in the Global file, which the check of the
    /// project file alone does not see. The name must be one of the profiles the run resolved
    /// at its start (built in and Global), so a save cannot break the next start.
    /// Refuses a sign-in way the run's agent does not have, listing its ways (wave 14, ruling
    /// N6). An agent without a credentials block refuses the key.
    static func checkSignIn(_ way: String, ways: [String]) throws(AviaryError) {
        guard !ways.isEmpty else {
            throw AviaryError(
                .invalidState,
                message: "run.agent.signIn was not saved: the run's agent has no sign-in ways.")
        }
        guard ways.contains(way) else {
            throw AviaryError(
                .invalidState,
                message: "run.agent.signIn was not saved: it must be one of the agent's sign-in "
                    + "ways: \(ways.joined(separator: ", ")).")
        }
    }

    /// Refuses a hook set that is not `none` and not one of the run's agent's
    /// `context.hookSets`, listing them (stage 3, ruling S4).
    static func checkHookSet(_ name: String, sets: [String]) throws(AviaryError) {
        guard name == "none" || sets.contains(name) else {
            let listed = (["none"] + sets).joined(separator: ", ")
            throw AviaryError(
                .invalidState,
                message: "run.agent.hookSet was not saved: it must be one of: \(listed).")
        }
    }

    static func checkProfile(_ name: String, run: Run) throws(AviaryError) {
        guard
            case .object(let profiles)? = ProjectSettingRows.lookup(
                run.effectiveConfig, ["vm", "profiles"])
        else { return }
        guard profiles[name] != nil else {
            throw AviaryError(
                .invalidState,
                message: "\(RunSettingKey.vmProfile.rawValue) was not saved: no such profile.")
        }
    }

    static func reply(run: Run, key: RunSettingKey, value: AgentPermissionFile.Scalar?)
        -> SetProjectSettingReply
    {
        switch value {
        case .list(let items)?:
            return SetProjectSettingReply(runId: run.id.rawValue, key: key.rawValue, values: items)
        case .int(let number)?:
            return SetProjectSettingReply(
                runId: run.id.rawValue, key: key.rawValue, value: String(number))
        case .string(let text)?:
            return SetProjectSettingReply(runId: run.id.rawValue, key: key.rawValue, value: text)
        case .bool(let flag)?:
            return SetProjectSettingReply(
                runId: run.id.rawValue, key: key.rawValue, value: flag ? "true" : "false")
        case nil:
            return SetProjectSettingReply(runId: run.id.rawValue, key: key.rawValue)
        }
    }
}

/// The rows of `runSettings`, made from a stored run.
enum ProjectSettingRows {
    static func row(_ key: RunSettingKey, run: Run) -> RunSettingRow {
        let steps = key.rawValue.split(separator: ".").map(String.init)
        let tree = run.effectiveConfig
        var value = lookup(tree, steps)
        var originPath = key.rawValue
        if key == .image {
            var shown = (value?.text).flatMap { $0 }
            if shown == nil, let id = run.imageId { shown = id.description }
            return RunSettingRow(
                key: key.rawValue, value: shown, level: imageLevel(run), savable: false)
        }
        // The profile's value when the run does not set the key (spec 8.11).
        if value == nil, key == .vmCpus || key == .vmMemory,
            case .string(let profile)? = lookup(tree, ["run", "vm", "profile"])
        {
            let profilePath = ["vm", "profiles", profile, steps[2]]
            value = lookup(tree, profilePath)
            originPath = profilePath.joined(separator: ".")
        }
        let shown: (value: String?, values: [String]?) = value.map(text(of:)) ?? (nil, nil)
        return RunSettingRow(
            key: key.rawValue, value: shown.value, values: key.isList ? (shown.values ?? []) : nil,
            level: level(run.configOrigins, path: originPath), savable: key.isSavable)
    }

    /// The values a word key accepts (amendment C45), nil for any other key.
    static func choices(_ key: RunSettingKey) -> [String]? {
        switch key {
        case .contextAtAct: return ProjectSettingLimits.contextAtActValues
        case .autoContext, .autoMemory, .autoModel: return ProjectSettingLimits.autoLevelValues
        case .autoProvider: return ProjectSettingLimits.autoProviderValues
        default: return nil
        }
    }

    /// What `key` accepts, for the row (protocol 18). The context size is narrowed to the
    /// agent's own range; an agent without a size setting takes `auto` only.
    static func limits(_ key: RunSettingKey, agent: AgentModelOptions) -> RunSettingLimits? {
        switch key {
        case .contextSize:
            guard let range = agent.contextSizeRange else {
                return RunSettingLimits(choices: [ContextChecks.auto])
            }
            return RunSettingLimits(
                minimum: max(range.lowerBound, ContextChecks.minimumSize),
                maximum: min(range.upperBound, ContextChecks.maximumSize),
                choices: [ContextChecks.auto])
        case .contextWarnAt:
            let range = ProjectSettingLimits.contextWarnAtRange
            return RunSettingLimits(minimum: range.lowerBound, maximum: range.upperBound)
        case .contextActAt:
            let range = ProjectSettingLimits.contextActAtRange
            return RunSettingLimits(minimum: range.lowerBound, maximum: range.upperBound)
        default:
            guard let choices = choices(key) else { return nil }
            let refused = choices.filter { ProjectSettingInput.gate(key, $0) != nil }
            return RunSettingLimits(choices: choices, unavailable: refused)
        }
    }

    /// The level of the record at `path`; no record means the default.
    static func level(_ origins: RecordJSON?, path: String) -> RunSettingLevel {
        guard case .object(let all)? = origins, case .object(let record)? = all[path],
            case .string(let raw)? = record["level"]
        else { return .default }
        switch raw {
        case "global": return .global
        case "agent": return .agent
        case "project", "projectAgent": return .project
        case "run": return .run
        default: return .default
        }
    }

    /// Spec is silent: the image row's level. A run-level image is This run, a project image
    /// or a golden image (custom image, premium plan, phase E) is the project's, a base image is
    /// the default.
    static func imageLevel(_ run: Run) -> RunSettingLevel {
        let recorded = level(run.configOrigins, path: RunSettingKey.image.rawValue)
        if recorded == .run { return .run }
        switch run.imageId {
        case .golden?, .custom?: return .project
        case .base?, nil: return .default
        }
    }

    static func lookup(_ tree: RecordJSON?, _ steps: [String]) -> RecordJSON? {
        var node = tree
        for step in steps {
            guard case .object(let members)? = node else { return nil }
            node = members[step]
        }
        if case .null? = node { return nil }
        return node
    }

    static func text(of value: RecordJSON) -> (value: String?, values: [String]?) {
        switch value {
        case .array(let items):
            let texts = items.compactMap { scalarText($0) ?? ruleText($0) }
            return (texts.joined(separator: ", "), texts)
        default:
            return (scalarText(value), nil)
        }
    }

    static func text(of node: ConfigNode) -> (value: String?, values: [String]?) {
        if let items = node.sequence {
            let texts = items.compactMap { $0.string ?? $0.int.map(String.init) }
            return (texts.joined(separator: ", "), texts)
        }
        if let int = node.int { return (String(int), nil) }
        if let bool = node.bool { return (bool ? "true" : "false", nil) }
        return (node.string, nil)
    }

    /// An allow rule of `run.network.allow` as `host` or `host:port` (review L4). Nothing else
    /// of the rule is shown: not its credential slot, methods or paths.
    static func ruleText(_ value: RecordJSON) -> String? {
        guard case .object(let rule) = value, case .string(let host)? = rule["host"] else {
            return nil
        }
        switch rule["port"] {
        case .int(let port)?: return "\(host):\(port)"
        case .double(let port)? where port == port.rounded() && (1...65535).contains(port):
            return "\(host):\(Int(port))"
        default: return host
        }
    }

    private static func scalarText(_ value: RecordJSON) -> String? {
        switch value {
        case .string(let text): return text
        case .int(let number): return String(number)
        case .double(let number):
            return number == number.rounded() ? String(Int64(number)) : String(number)
        case .bool(let flag): return flag ? "true" : "false"
        default: return nil
        }
    }
}

extension RecordJSON {
    fileprivate var text: String? { ProjectSettingRows.text(of: self).value }
}
