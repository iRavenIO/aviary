import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryRuns
import Foundation
import Synchronization

// The run's Settings tab: the rows of one run and the save of
// one key of a fixed list in the run's project file. A save never changes a running run.

extension LiveAllowRules {
    /// The rows of the Settings tab, in the order of `RunSettingKey.allCases`, then
    /// `image.rosetta`, which `aviary settings` lists and the app leaves out. The value and
    /// its level come from what the run stored at its start (its effective configuration and
    /// the resolver's record of origins); the project value from the project file as it is now.
    func runSettings(run: Run) async throws(AviaryError) -> RunSettingsReply {
        var projectText: (text: String, url: URL)?
        if let path = root.projectFilePath(id: run.projectId),
            let file = try? await store.read(path: path), file.diagnostics.isEmpty
        {
            projectText = (file.text, URL(fileURLWithPath: path))
        }
        let policy = await policy(of: run)
        let rows = RunSettingKey.allCases.map { key in
            var row = ProjectSettingRows.row(key, run: run)
            if key == .agentSignIn {
                // The ways of the run's agent, in the definition's order.
                row.limits = RunSettingLimits(choices: agentSignInWays(run.agentId))
            }
            if key == .contextSift {
                // An agent with no Sift cannot take a level.
                if agentHasSift(run.agentId) {
                    row.limits = RunSettingLimits(choices: ProjectSettingInput.siftLevels)
                } else {
                    row.savable = false
                }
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
            // A key the policy forces is locked and not savable; an allowed set or
            // range narrows the limits.
            if let facts = ConfigKeyRows.facts(
                keys: key.rawValue.split(separator: ".").map(String.init), under: policy)
            {
                row.policyId = facts.policyId
                row.policyVersion = facts.policyVersion
                if facts.locked {
                    row.locked = true
                    row.savable = false
                    row.level = .policy
                }
                if let allowed = facts.allowed {
                    row.limits = ConfigKeyRows.narrow(row.limits, by: allowed)
                }
            }
            return row
        }
        return RunSettingsReply(
            runId: run.id.rawValue, rows: rows + [ProjectSettingRows.rosetta(run)])
    }

    /// Saves one key in the run's project file. The key must be one of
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
        if key == .contextSift, value != nil, !agentHasSift(run.agentId) {
            throw AviaryError(
                .invalidState,
                message: "\(key.rawValue) was not saved: the agent has no output sifting.")
        }
        let steps = key.rawValue.split(separator: ".").map(String.init)
        // The key named meets the run's policy before anything is read or
        // written. Removing the key is never refused: a forced value stays forced.
        try PolicyGate.checkSet(
            KeyPath(steps.map { .key($0) }), to: value.map(Self.policyNode),
            under: await policy(of: run))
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
        let reply = ProjectSettingInput.reply(run: run, key: key, value: value)
        // The value the file already has: no write and no event.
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
            // The save checks again against the other files as they are then.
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

    /// `setKeepRunning`: marks a live run to stay up, or takes the mark off.
    /// Only the run's row changes; the project file does not. A nil rule keeps the stored one. A
    /// run that is ending has decided already whether it comes back, and a run that can never
    /// come back is not marked.
    func setKeepRunning(
        _ request: SetKeepRunningRequest, run: Run, isDesktop: Bool, isEnding: Bool = false
    ) async throws(AviaryError) {
        func refuse(_ why: String) -> AviaryError {
            AviaryError(.invalidState, message: "Keep running was not changed: \(why).")
        }
        guard !run.state.isEnded else { throw refuse("the run has ended") }
        guard !isEnding else { throw refuse("the run is ending") }
        guard !isDesktop else { throw refuse("the Desktop run cannot keep running") }
        if request.on, let why = KeptRunLimits.neverComesBack(run) { throw refuse(why) }
        var rule: RestartRule?
        if let text = request.rule {
            guard let known = RestartRule(rawValue: text) else {
                throw refuse("the restart rule is not known")
            }
            rule = known
        }
        let policy = await policy(of: run)
        var changes: [(RunSettingKey, AgentPermissionFile.Scalar)] = [
            (.keepRunning, .bool(request.on))
        ]
        if let rule { changes.append((.restart, .string(rule.rawValue))) }
        for (key, value) in changes {
            let steps = key.rawValue.split(separator: ".").map(String.init)
            if ConfigKeyRows.facts(keys: steps, under: policy)?.locked == true {
                throw refuse("the policy locks \(key.rawValue)")
            }
            try PolicyGate.checkSet(
                KeyPath(steps.map { .key($0) }), to: Self.policyNode(value), under: policy)
        }
        let on = request.on
        let stored = rule
        guard let database else {
            throw AviaryError(.internal, message: "Keep running is not available.")
        }
        do {
            try await database.write { try $0.setRunKeepRunning(id: run.id, on: on, rule: stored) }
        } catch {
            throw (error as? AviaryError)
                ?? AviaryError(.internal, message: "Keep running could not be saved.")
        }
        await writeEvent(
            run: run.id, summary: "Keep running \(on ? "turned on" : "turned off")",
            attrs: ["note": .string("keep-running-changed"), "on": .bool(on)])
    }

    /// A value to save as the policy check reads it.
    static func policyNode(_ value: AgentPermissionFile.Scalar) -> ConfigNode {
        let mark = SourceMark(file: "<request>", line: 1, column: 1)
        switch value {
        case .bool(let b): return ConfigNode(.bool(b), mark: mark)
        case .int(let i): return ConfigNode(.int(i), mark: mark)
        case .string(let s): return ConfigNode(.string(s), mark: mark)
        case .list(let items):
            return ConfigNode(
                .sequence(items.map { ConfigNode(.string($0), mark: mark) }), mark: mark)
        }
    }
}

/// The checks of `setProjectSetting`'s input, before any file is read.
enum ProjectSettingInput {
    static let unsavable = "This setting cannot be saved for the project."

    /// The country table a saved or requested `blockCountries` is checked against: the one a run start reads. Tests point it at the repository's copy.
    static let countryTable = Mutex<URL>(LiveRunGateways.bundledCountryTable)

    /// The key, when it is one of the fixed list and the schema gives it level P.
    /// The values of `run.context.sift`.
    static let siftLevels = ["off", "cap", "smart"]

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
            // levels (`blockCountries`), so it is written; so is an empty MCP
            // allowlist, which means no server. For the other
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
        // No control-character check here: each key's own allow-list below is stricter, and `AgentPermissionFile.Scalar.quoted` refuses control characters for any
        // string it writes.
        guard value.utf8.count <= ProjectSettingLimits.maxValueBytes else { throw refuse() }
        switch key {
        case .vmCpus:
            // An upper bound of 1024 keeps the number small and the schema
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
        case .agentSignIn:
            // The form of a way id; `checkSignIn` checks it against the
            // agent's definition.
            guard value.utf8.count <= 32,
                value.unicodeScalars.allSatisfy({
                    $0.isASCII
                        && (CharacterSet.lowercaseLetters.contains($0)
                            || CharacterSet.decimalDigits.contains($0) || $0 == "-")
                })
            else { throw refuse() }
        case .filesystemSyncFromMac, .agentSubagents, .keepRunning:
            // A boolean: only the two words, so the file never gets another form.
            guard value == "true" || value == "false" else { throw refuse() }
            return .bool(value == "true")
        case .agentFold:
            // Only the three words, so the file never gets another form.
            guard ConfigFoldMode(rawValue: value) != nil else { throw refuse() }
        case .agentHookSet:
            // The form of a name; `checkHookSet` checks it against the agent's definition.
            guard AgentModelValue.isValid(value) else { throw refuse() }
        case .restart:
            guard RestartRule(rawValue: value) != nil else { throw refuse() }
        case .contextSift:
            guard siftLevels.contains(value) else { throw refuse() }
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
    /// place (1 is the first); nil when the list is sound. Each list key has its own form. The schema and the meaning checks of the file check again on the
    /// edited text. With `quoting`, as for a start request whose sender sees the reply, the
    /// entry is quoted too (escaped), unless it holds a control or format character.
    ///
    /// A `blockCountries` code must be one the country table knows; the table is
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
                    return "\(place) has a part of an IPv4 address with a leading zero, which "
                        + "some tools read as octal. Write 10.0.0.1, not 010.0.0.1."
                }
                if let length = entry.split(separator: "/").dropFirst().first.flatMap({ Int($0) }),
                    FirewallChecks.isIPv6(host),
                    FirewallChecks.cutsTheMappedRange(host, length: length)
                {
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
                    // Allow and deny keep accepting such a pattern.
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

    /// A profile may be defined in the Global file, which the check of the
    /// project file alone does not see. The name must be one of the profiles the run resolved
    /// at its start (built in and Global), so a save cannot break the next start.
    /// Refuses a sign-in way the run's agent does not have, listing its ways. An agent without a credentials block refuses the key.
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
    /// `context.hookSets`, listing them.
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
        // The profile's value when the run does not set the key.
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

    /// `image.rosetta` as the run started with it. Read only: it is set in the project's file.
    static func rosetta(_ run: Run) -> RunSettingRow {
        let key = "image.rosetta"
        let value = lookup(run.effectiveConfig, ["image", "rosetta"]).map(text(of:))?.value
        return RunSettingRow(
            key: key, value: value, level: level(run.configOrigins, path: key), savable: false)
    }

    static func level(_ origins: RecordJSON?, path: String) -> RunSettingLevel {
        guard case .object(let all)? = origins, case .object(let record)? = all[path],
            case .string(let raw)? = record["level"]
        else { return .default }
        switch raw {
        case "global": return .global
        case "agent": return .agent
        case "project", "projectAgent": return .project
        case "run": return .run
        case "policy": return .policy
        case "policyDefault": return .policyDefault
        default: return .default
        }
    }

    /// The image row's level. A run-level image is This run, a project image
    /// or a golden image (custom image) is the project's, a base image is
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

    /// An allow rule of `run.network.allow` as `host` or `host:port`. Nothing else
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
