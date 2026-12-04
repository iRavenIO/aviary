import AviaryKit
import Foundation
import Observation

// The run's Settings tab (rulings L1 and L6 of the wave 12 plan of M5, protocol 16).

/// The texts of the Settings tab. All values are shown as plain text.
public enum RunSettingsText {
    public static let header =
        "Changes are saved for this project and hold from the next start or Resume."
    public static let foldersNote = "Further folders are read-only in the VM."
    public static let addFolder = "Add folder\u{2026}"
    public static let removeFolder = "Remove"
    public static let save = "Save"
    public static let projectFolder = "Project folder"
    public static let noFolders = "No further folders are saved for this project."
    public static let notSet = "Not set"
    public static let none = "None"
    public static let loading = "Reading the settings of this run."
    public static let loadFailed = "The settings of this run could not be read."
    public static let saveFailed = "The setting could not be saved."
    public static let tooManyFolders =
        "At most \(ProjectSettingLimits.maxVolumes) further folders can be saved for a project."

    public static func duplicateFolder(_ path: String) -> String {
        "This folder is already in the list: \(RunSettingsText.middleCut(path))."
    }

    public static func invalidFolder(_ path: String) -> String {
        "This folder cannot be used because its path is not valid: "
            + "\(RunSettingsText.middleCut(path))."
    }

    public static func savedNext(_ value: String) -> String { "Saved for the next start: \(value)" }

    /// The quiet tag of a row: the level its value came from.
    public static func level(_ level: RunSettingLevel) -> String {
        switch level {
        case .default: "Default"
        case .global: "Global"
        case .agent: "Agent"
        case .project: "Project"
        case .run: "This run"
        }
    }

    public static func title(for key: RunSettingKey) -> String {
        switch key {
        case .agentModel: "Model"
        case .agentEffort: "Effort"
        case .agentPermissions: "Permissions"
        case .vmProfile: "Profile"
        case .vmCpus: "CPUs"
        case .vmMemory: "Memory"
        case .networkMode: "Mode"
        case .networkAllow: "Allowed hosts"
        case .filesystemMode: "Folder access"
        case .filesystemVolumes: "Further folders"
        case .image: "Image"
        }
    }

    /// Plain text cut in the middle to at most `limit` characters, so the start and the end of
    /// a long path both show.
    public static func middleCut(_ text: String, limit: Int = 96) -> String {
        let safe = EventRows.safe(text, limit: Int.max)
        guard safe.count > limit, limit > 1 else { return safe }
        let head = (limit - 1) / 2
        let tail = limit - 1 - head
        return String(safe.prefix(head)) + "\u{2026}" + String(safe.suffix(tail))
    }
}

/// The groups of the tab, in their order. Ports and the firewall come in wave 13.
public enum RunSettingGroup: String, CaseIterable, Sendable, Identifiable {
    case agent = "Agent"
    case virtualMachine = "Virtual machine"
    case network = "Network"
    case folders = "Folders"
    case image = "Image"

    public var id: String { rawValue }

    public static func of(_ key: RunSettingKey) -> RunSettingGroup {
        switch key {
        case .agentModel, .agentEffort, .agentPermissions: .agent
        case .vmProfile, .vmCpus, .vmMemory: .virtualMachine
        case .networkMode, .networkAllow: .network
        case .filesystemMode, .filesystemVolumes: .folders
        case .image: .image
        }
    }
}

public struct RunSettingOption: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// How a row can be changed. Never free text where the daemon has a fixed set.
public enum RunSettingControl: Equatable, Sendable {
    case readOnly
    case picker(options: [RunSettingOption], selection: String)
    /// A number with bounds; `value` is the draft the Save control sends.
    case stepper(range: ClosedRange<Int>, unit: String?, value: Int, changed: Bool)
    /// The list of further folders with Add and Remove.
    case folders
}

/// One row as the tab draws it.
public struct RunSettingItem: Identifiable, Equatable, Sendable {
    public var id: String { key.rawValue }
    public let key: RunSettingKey
    public let title: String
    public let value: String
    public let level: String
    public let control: RunSettingControl
    /// The project file's value when it differs from the run's value.
    public let savedNext: String?
    /// The daemon's refusal or the app's own check, in plain words.
    public let error: String?
}

public struct RunSettingSection: Identifiable, Equatable, Sendable {
    public var id: String { group.rawValue }
    public let group: RunSettingGroup
    public let items: [RunSettingItem]
}

/// The fixed sets the pickers offer. Models and effort levels come from the run's policy.
public struct RunSettingChoices: Equatable, Sendable {
    /// The built-in profiles (spec 8.11).
    public static let builtInProfiles = ["small", "standard", "large"]

    public var models: [String]
    public var efforts: [String]
    public var profiles: [String]

    public init(
        models: [String] = [], efforts: [String] = [],
        profiles: [String] = RunSettingChoices.builtInProfiles
    ) {
        self.models = models
        self.efforts = efforts
        self.profiles = profiles
    }
}

/// The open panel for folders, behind a protocol so tests use a fake. It answers paths only;
/// the daemon, not the app, reads the folders (ruling L6).
@MainActor
public protocol FolderPicking {
    func pickFolders() async -> [String]
}

/// What the Settings tab of one run shows and does. It reads the rows from the daemon and saves
/// only through `setProjectSetting`; a saved value shows after the rows are read again.
@MainActor @Observable
public final class RunSettingsModel {
    public let runId: String
    /// The run's project folder, shown read-only and never accepted as a further folder.
    public let projectPath: String
    public private(set) var rows: [RunSettingRow] = []
    public private(set) var isLoaded = false
    public private(set) var loadError: String?
    public private(set) var rowErrors: [RunSettingKey: String] = [:]
    public private(set) var savingKey: RunSettingKey?
    /// The drafts of the number rows, before Save.
    public private(set) var drafts: [RunSettingKey: Int] = [:]
    public let cpuRange: ClosedRange<Int>
    /// Memory in GB.
    public let memoryRange: ClosedRange<Int>

    @ObservationIgnored private let client: any RunSettingsClient

    /// Spec is silent on the bounds of the steppers: CPUs from 1 to the Mac's cores, memory
    /// from 1 GB to the Mac's memory. The daemon checks the value again.
    public init(
        runId: String, projectPath: String, client: any RunSettingsClient,
        cpuRange: ClosedRange<Int>? = nil, memoryRange: ClosedRange<Int>? = nil
    ) {
        self.runId = runId
        self.projectPath = projectPath
        self.client = client
        self.cpuRange = cpuRange ?? 1...max(1, ProcessInfo.processInfo.activeProcessorCount)
        self.memoryRange =
            memoryRange ?? 1...max(1, Int(ProcessInfo.processInfo.physicalMemory >> 30))
    }

    public func load() async {
        do {
            let reply = try await client.runSettings(runId: runId)
            rows = reply.rows
            isLoaded = true
            loadError = nil
        } catch {
            loadError = Self.describe(error, fallback: RunSettingsText.loadFailed)
        }
    }

    public func row(_ key: RunSettingKey) -> RunSettingRow? {
        rows.first { $0.key == key.rawValue }
    }

    /// The further folders the project file holds now: the list the controls edit.
    public var projectFolders: [String] {
        row(.filesystemVolumes)?.projectValues ?? []
    }

    /// True when the folder list can be saved for the project.
    public var canEditFolders: Bool {
        row(.filesystemVolumes)?.savable == true && RunSettingKey.filesystemVolumes.isSavable
    }

    /// The rows in their groups; a group with no row is left out. Rows of keys this app does
    /// not know are left out too.
    public func sections(choices: RunSettingChoices) -> [RunSettingSection] {
        let items = rows.compactMap { row -> RunSettingItem? in
            guard let key = RunSettingKey(rawValue: row.key) else { return nil }
            return item(key: key, row: row, choices: choices)
        }
        return RunSettingGroup.allCases.compactMap { group in
            let inGroup = items.filter { RunSettingGroup.of($0.key) == group }
            return inGroup.isEmpty ? nil : RunSettingSection(group: group, items: inGroup)
        }
    }

    // MARK: Saving

    /// Saves a scalar key for the project; nil or "" removes it from the project file.
    public func save(_ key: RunSettingKey, value: String?) async {
        guard !key.isList, key.isSavable, row(key)?.savable == true else { return }
        await perform(key) { client, runId in
            try await client.setProjectSetting(
                runId: runId, key: key.rawValue, value: value, values: nil)
        }
    }

    /// Sets the draft of a number row, held within its bounds.
    public func setDraft(_ key: RunSettingKey, _ number: Int) {
        guard let range = range(of: key) else { return }
        drafts[key] = min(max(number, range.lowerBound), range.upperBound)
    }

    /// Saves the draft of a number row.
    public func saveDraft(_ key: RunSettingKey) async {
        guard let number = drafts[key] else { return }
        let value = key == .vmMemory ? "\(number)GB" : "\(number)"
        await save(key, value: value)
        if rowErrors[key] == nil { drafts[key] = nil }
    }

    /// Adds folders to the project's list and saves the whole list. A folder that is already in
    /// the list, the project folder, a path that is not a folder path, or more than the limit is
    /// refused here, before the call.
    public func addFolders(_ paths: [String]) async {
        guard canEditFolders, savingKey == nil else { return }
        rowErrors[.filesystemVolumes] = nil
        var list = projectFolders
        for raw in paths {
            let path = Self.normalized(raw)
            guard ProjectSettingLimits.isVolumeForm(path) else {
                rowErrors[.filesystemVolumes] = RunSettingsText.invalidFolder(raw)
                return
            }
            guard !list.contains(path), path != Self.normalized(projectPath) else {
                rowErrors[.filesystemVolumes] = RunSettingsText.duplicateFolder(path)
                return
            }
            list.append(path)
        }
        guard list.count <= ProjectSettingLimits.maxVolumes else {
            rowErrors[.filesystemVolumes] = RunSettingsText.tooManyFolders
            return
        }
        guard list != projectFolders else { return }
        await saveFolders(list)
    }

    /// Opens the picker and adds what it answers.
    public func addFolders(using picker: any FolderPicking) async {
        guard canEditFolders, savingKey == nil else { return }
        let paths = await picker.pickFolders()
        guard !paths.isEmpty else { return }
        await addFolders(paths)
    }

    /// Removes one folder from the project's list and saves the rest.
    public func removeFolder(_ path: String) async {
        guard canEditFolders, savingKey == nil else { return }
        rowErrors[.filesystemVolumes] = nil
        let list = projectFolders.filter { $0 != path }
        guard list.count != projectFolders.count else { return }
        await saveFolders(list)
    }

    private func saveFolders(_ list: [String]) async {
        await perform(.filesystemVolumes) { client, runId in
            try await client.setProjectSetting(
                runId: runId, key: RunSettingKey.filesystemVolumes.rawValue, value: nil,
                values: list.isEmpty ? nil : list)
        }
    }

    private func perform(
        _ key: RunSettingKey,
        _ call: (any RunSettingsClient, String) async throws -> SetProjectSettingReply
    ) async {
        guard savingKey == nil else { return }
        savingKey = key
        rowErrors[key] = nil
        do {
            _ = try await call(client, runId)
            savingKey = nil
            await load()
        } catch {
            savingKey = nil
            rowErrors[key] = Self.describe(error, fallback: RunSettingsText.saveFailed)
        }
    }

    // MARK: Rows

    private func item(key: RunSettingKey, row: RunSettingRow, choices: RunSettingChoices)
        -> RunSettingItem
    {
        RunSettingItem(
            key: key, title: RunSettingsText.title(for: key), value: display(key: key, row: row),
            level: RunSettingsText.level(row.level),
            control: control(key: key, row: row, choices: choices),
            savedNext: savedNext(key: key, row: row), error: rowErrors[key])
    }

    private func display(key: RunSettingKey, row: RunSettingRow) -> String {
        if key.isList {
            let items = row.values ?? []
            return items.isEmpty
                ? RunSettingsText.none
                : items.map { RunSettingsText.middleCut($0) }.joined(separator: ", ")
        }
        guard let value = row.value, !value.isEmpty else {
            return key == .agentModel || key == .agentEffort
                ? SessionSettingsText.agentValue(nil) : RunSettingsText.notSet
        }
        return text(key: key, value: value)
    }

    private func text(key: RunSettingKey, value: String) -> String {
        switch key {
        case .agentPermissions:
            return SessionSettingsText.agentPermissionMode(value == "true" ? .skip : .ask)
        case .networkMode:
            if let mode = NetworkMode(rawValue: value) {
                return SessionSettingsText.networkMode(mode)
            }
        case .agentModel, .agentEffort:
            return SessionSettingsText.agentValue(value)
        default: break
        }
        return RunSettingsText.middleCut(value)
    }

    private func savedNext(key: RunSettingKey, row: RunSettingRow) -> String? {
        if key.isList {
            guard let saved = row.projectValues, saved != (row.values ?? []) else { return nil }
            return RunSettingsText.savedNext(
                saved.isEmpty
                    ? RunSettingsText.none
                    : saved.map { RunSettingsText.middleCut($0) }.joined(separator: ", "))
        }
        guard let saved = row.projectValue, saved != row.value else { return nil }
        return RunSettingsText.savedNext(text(key: key, value: saved))
    }

    private func control(key: RunSettingKey, row: RunSettingRow, choices: RunSettingChoices)
        -> RunSettingControl
    {
        guard row.savable, key.isSavable else { return .readOnly }
        let current = row.projectValue ?? row.value
        switch key {
        case .agentModel:
            return agentPicker(list: choices.models, current: current)
        case .agentEffort:
            return agentPicker(list: choices.efforts, current: current)
        case .vmProfile:
            var names = choices.profiles
            if let current, !current.isEmpty, !names.contains(current) { names.append(current) }
            return .picker(
                options: names.map {
                    RunSettingOption(id: $0, title: RunSettingsText.middleCut($0))
                },
                selection: current ?? "")
        case .networkMode:
            return .picker(
                options: SessionSettingsText.networkModes.map {
                    RunSettingOption(id: $0.rawValue, title: SessionSettingsText.networkMode($0))
                },
                selection: current ?? "")
        case .vmCpus, .vmMemory:
            guard let range = range(of: key) else { return .readOnly }
            let saved =
                key == .vmMemory ? current.flatMap(Self.gigabytes) : current.flatMap { Int($0) }
            let base = min(max(saved ?? range.lowerBound, range.lowerBound), range.upperBound)
            let draft = drafts[key]
            return .stepper(
                range: range, unit: key == .vmMemory ? "GB" : nil, value: draft ?? base,
                changed: draft != nil && draft != saved)
        case .filesystemVolumes:
            return .folders
        default:
            return .readOnly
        }
    }

    /// A picker of Default and the daemon's list; read-only when the run gave no list, so no
    /// free text is ever offered.
    private func agentPicker(list: [String], current: String?) -> RunSettingControl {
        guard !list.isEmpty else { return .readOnly }
        return .picker(
            options: SessionSettingsText.agentOptions(list: list, current: current).map {
                RunSettingOption(id: $0.id, title: $0.title)
            },
            selection: current ?? "")
    }

    private func range(of key: RunSettingKey) -> ClosedRange<Int>? {
        switch key {
        case .vmCpus: cpuRange
        case .vmMemory: memoryRange
        default: nil
        }
    }

    /// "16GB", "16 GB", "16G" or "2048 MB" as whole GB, rounded up; nil for any other form.
    static func gigabytes(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).uppercased()
        let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 9, let number = Int(digits) else { return nil }
        let unit = trimmed.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        switch unit {
        case "GB", "G": return number
        case "MB", "M": return (number + 1023) / 1024
        default: return nil
        }
    }

    /// A folder path without a trailing slash.
    static func normalized(_ path: String) -> String {
        var out = path
        while out.count > 1, out.hasSuffix("/") { out.removeLast() }
        return out
    }

    private static func describe(_ error: Error, fallback: String) -> String {
        if let e = error as? AviaryError, !e.message.isEmpty {
            return EventRows.safe(e.message, limit: 240)
        }
        return fallback
    }
}
