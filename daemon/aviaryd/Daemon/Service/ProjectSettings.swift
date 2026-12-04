import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation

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
        let rows = RunSettingKey.allCases.map { key in
            var row = ProjectSettingRows.row(key, run: run)
            if key.isSavable, let projectText {
                let steps = key.rawValue.split(separator: ".").map(String.init)
                let node = AgentPermissionFile.node(
                    steps[2], section: steps[1], in: projectText.text, url: projectText.url)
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
            steps[2], section: steps[1], to: value, in: file.text, path: path)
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
            guard let values, !values.isEmpty else { return nil }
            guard values.count <= ProjectSettingLimits.maxVolumes,
                values.allSatisfy(ProjectSettingLimits.isVolumeForm),
                Set(values).count == values.count
            else { throw refuse() }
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

    /// Spec is silent: a profile may be defined in the Global file, which the check of the
    /// project file alone does not see. The name must be one of the profiles the run resolved
    /// at its start (built in and Global), so a save cannot break the next start.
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

    /// Spec is silent: the image row's level. A run-level image is This run, a golden image is
    /// the project's, a base image is the default.
    static func imageLevel(_ run: Run) -> RunSettingLevel {
        let recorded = level(run.configOrigins, path: RunSettingKey.image.rawValue)
        if recorded == .run { return .run }
        if case .golden? = run.imageId { return .project }
        return .default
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
