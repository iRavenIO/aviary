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

    public static func title(for key: RunSettingKey) -> String { key.info.title }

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

/// The groups of the tab, in their order. Ports and Firewall are ruling M8 of wave 13.
public enum RunSettingGroup: String, CaseIterable, Sendable, Identifiable {
    case agent = "Agent"
    case virtualMachine = "Virtual machine"
    case network = "Network"
    case firewall = "Firewall"
    case ports = "Ports"
    case folders = "Folders"
    case image = "Image"
    /// The `auto.*` keys (amendment C45, plan section 10 B).
    case advice = "Advice"

    public var id: String { rawValue }

    public static func of(_ key: RunSettingKey) -> RunSettingGroup {
        switch key.info.group {
        case .agent: .agent
        case .virtualMachine: .virtualMachine
        case .network: .network
        case .firewall: .firewall
        case .ports: .ports
        case .folders: .folders
        case .image: .image
        case .advice: .advice
        }
    }
}

public struct RunSettingOption: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    /// False for a value the daemon marks unavailable: shown, disabled, with the reason in
    /// the title.
    public let available: Bool

    public init(id: String, title: String, available: Bool = true) {
        self.id = id
        self.title = title
        self.available = available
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
    /// A list of the Ports or Firewall group with Add and Remove (ruling M8).
    case list(RunSettingListKind)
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
    /// Lines of help under the row, such as one per value of `run.context.atAct`.
    public var help: [String] = []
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

    /// The models, from `SessionSettingsModel.modelEntries`: the session panel's own list
    /// (task G-4 of the premium plan).
    public var models: [AgentModelEntry]
    public var efforts: [String]
    public var profiles: [String]
    /// The countries the blocked-countries picker offers, from the country table's names.
    public var countries: [RunSettingCountry]

    public init(
        models: [AgentModelEntry] = [], efforts: [String] = [],
        profiles: [String] = RunSettingChoices.builtInProfiles,
        countries: [RunSettingCountry] = []
    ) {
        self.models = models
        self.efforts = efforts
        self.profiles = profiles
        self.countries = countries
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
    public private(set) var loadError: String? {
        didSet { AppLog.showed(loadError, on: "RunSettingsModel") }
    }
    public private(set) var rowErrors: [RunSettingKey: String] = [:]
    public private(set) var savingKey: RunSettingKey?
    /// The drafts of the number rows, before Save.
    public private(set) var drafts: [RunSettingKey: Int] = [:]
    public let cpuRange: ClosedRange<Int>
    /// Memory in GB.
    public let memoryRange: ClosedRange<Int>

    /// The run's agent: the golden image choice is per project and agent.
    public let agentId: String?
    /// The tags of the golden images of this project and agent, sorted.
    public private(set) var goldenTags: [CustomImageTag] = []
    /// The choice saved from this window. Nil until one is saved: no call reads the saved
    /// choice back (premium plan E6c).
    public private(set) var goldenChoice: CustomImageChoice?
    public private(set) var goldenError: String? {
        didSet { if goldenError != nil { goldenFailures += 1 } }
    }
    /// How many golden image failures were set, so the same one twice shows its toast again.
    public private(set) var goldenFailures = 0
    public private(set) var goldenSaving = false

    @ObservationIgnored private let client: any RunSettingsClient
    @ObservationIgnored private let golden: (any GoldenImagesClient)?

    /// Spec is silent on the bounds of the steppers: CPUs from 1 to the Mac's cores, memory
    /// from 1 GB to the Mac's memory. The daemon checks the value again.
    public init(
        runId: String, projectPath: String, client: any RunSettingsClient,
        cpuRange: ClosedRange<Int>? = nil, memoryRange: ClosedRange<Int>? = nil,
        agentId: String? = nil, golden: (any GoldenImagesClient)? = nil
    ) {
        self.runId = runId
        self.projectPath = projectPath
        self.client = client
        self.agentId = agentId
        self.golden = golden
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
        await loadGolden()
    }

    // MARK: Golden image for this project (premium plan E6c)

    /// True when the Image group shows the row: a daemon that knows golden images and a run
    /// with an agent.
    public var showsGoldenRow: Bool { golden != nil && agentId?.isEmpty == false }

    /// Newest, None, then the tags of this project and agent. A saved tag that is no longer
    /// listed stays in the list, so the picker can show it.
    public var goldenOptions: [CustomImageChoice] {
        var tags = goldenTags
        if case .tag(let saved) = goldenChoice, !tags.contains(saved) { tags.append(saved) }
        return [.newest, .none] + tags.map { .tag($0) }
    }

    /// Reads the tags of the golden images of this project and agent.
    public func loadGolden() async {
        guard showsGoldenRow, let golden, let agentId else { return }
        do {
            let request = try ListCustomImagesRequest(projectRoot: projectPath, agentId: agentId)
            let images = try await golden.listCustomImages(request)
            let tags = Set(
                images.filter { $0.agentId == agentId && $0.projectPath == projectPath }
                    .compactMap(\.tag))
            goldenTags = tags.sorted { $0.rawValue < $1.rawValue }
            goldenError = nil
        } catch {
            goldenError = Self.describe(error, fallback: GoldenChoiceText.loadFailed)
        }
    }

    /// Saves the choice for this project and agent; it holds from the next start.
    public func saveGoldenChoice(_ choice: CustomImageChoice) async {
        guard showsGoldenRow, let golden, let agentId, !goldenSaving else { return }
        goldenSaving = true
        defer { goldenSaving = false }
        do {
            try await golden.setCustomImageChoice(
                SetCustomImageChoiceRequest(
                    projectRoot: projectPath, agentId: agentId, choice: choice))
            goldenChoice = choice
            goldenError = nil
        } catch {
            goldenError = Self.describe(error, fallback: RunSettingsText.saveFailed)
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

    // MARK: Context size choice (amendment C70)

    /// The number range of the context size, or nil when the agent takes no size (its
    /// definition has no `context` size keys, Codex today) or the run has no size row.
    public var contextSizeRange: ClosedRange<Int>? {
        guard let sizeRow = row(.contextSize) else { return nil }
        return ContextSettingRows.sizeRange(sizeRow)
    }

    /// The saved choice of the size control; nil when the agent takes no size.
    public var contextSizeChoice: ContextSizeChoice? {
        guard contextSizeRange != nil, let sizeRow = row(.contextSize) else { return nil }
        let autoRow = row(.autoContext)
        return ContextSizeChoices.selection(
            size: sizeRow.projectValue ?? sizeRow.value,
            autoContext: autoRow?.projectValue ?? autoRow?.value)
    }

    /// True when the size and its choice can be saved for the project.
    public var canSaveContextSize: Bool {
        contextSizeRange != nil && row(.contextSize)?.savable == true
            && RunSettingKey.contextSize.isSavable
    }

    /// True when "Aviary decides" can be saved: `auto.context` is savable and `apply` is not
    /// marked unavailable.
    public var canLetAviaryDecideContextSize: Bool {
        guard canSaveContextSize, let autoRow = row(.autoContext), autoRow.savable,
            RunSettingKey.autoContext.isSavable
        else { return false }
        return !(autoRow.limits?.unavailable ?? []).contains(ContextSizeChoices.applyLevel)
    }

    /// Saves `choice` for the project: the size first, then `auto.context`. Stops at the first
    /// refusal, which shows on its row.
    public func saveContextSizeChoice(_ choice: ContextSizeChoice) async {
        guard canSaveContextSize, let sizeRow = row(.contextSize) else { return }
        if choice == .aviaryDecides, !canLetAviaryDecideContextSize { return }
        let autoRow = row(.autoContext)
        guard
            let writes = ContextSizeChoices.writes(
                for: choice, size: sizeRow.projectValue ?? sizeRow.value,
                autoContext: autoRow?.projectValue ?? autoRow?.value, range: contextSizeRange)
        else { return }
        for write in writes {
            await save(write.key, value: write.value)
            if rowErrors[write.key] != nil { return }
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

    // MARK: Ports and Firewall (ruling M8)

    /// True when a list of the Ports or Firewall group can be saved for the project.
    public func canEdit(_ key: RunSettingKey) -> Bool {
        key.isList && key != .filesystemVolumes && key != .networkAllow
            && row(key)?.savable == true && key.isSavable
    }

    /// The list the controls of `key` edit: the project file's list. For a key whose highest
    /// level wins (`keepsEmptyList`, the blocked countries) a project that does not set it yet
    /// starts from the run's list, so adding a country keeps the default and removing the last
    /// one saves an empty list that lifts it (ruling M4).
    public func editableList(_ key: RunSettingKey) -> [String] {
        guard let row = row(key) else { return [] }
        if let saved = row.projectValues { return saved }
        return key.keepsEmptyList ? (row.values ?? []) : []
    }

    /// The most entries the project's list of `key` may hold.
    public static func limit(of key: RunSettingKey) -> Int {
        switch key {
        case .ports: ProjectSettingLimits.maxPorts
        case .networkBlockAddresses: ProjectSettingLimits.maxBlockAddresses
        case .networkBlockCountries: ProjectSettingLimits.maxBlockCountries
        case .filesystemVolumes: ProjectSettingLimits.maxVolumes
        case .agentMcpAllow: ProjectSettingLimits.maxMcpServers
        default: ProjectSettingLimits.maxHostPatterns
        }
    }

    /// The entries of a Firewall list: the project's list, each with Remove, then the entries
    /// of the run that the project's list does not hold (from another level or this run only).
    public func entries(_ key: RunSettingKey, countries: [RunSettingCountry] = [])
        -> [RunSettingEntry]
    {
        let editable = canEdit(key) ? editableList(key) : []
        let running = row(key)?.values ?? []
        var out = editable.map {
            RunSettingEntry(
                value: $0, title: entryTitle(key: key, $0, countries: countries),
                removable: true,
                note: running.contains($0) ? nil : RunSettingsText.fromNextStart)
        }
        for value in running where !editable.contains(value) {
            out.append(
                RunSettingEntry(
                    value: value, title: entryTitle(key: key, value, countries: countries),
                    removable: false))
        }
        return out
    }

    /// The forwarded ports: those of the run with their newest live state from the run's
    /// events (the highest event id wins), then those saved for the next start.
    public func portEntries(events: [Event]) -> [RunSettingEntry] {
        var latest: [Int: (id: Int, state: PortForwardState)] = [:]
        for event in events {
            guard let state = PortForwardState(event: event), state.runId == runId else { continue }
            if let known = latest[state.macPort], known.id > event.id { continue }
            latest[state.macPort] = (event.id, state)
        }
        let editable = canEdit(.ports) ? editableList(.ports) : []
        let running = row(.ports)?.values ?? []
        var out: [RunSettingEntry] = []
        for value in running {
            let port = RunSettingPort(entry: value)
            let state = port.flatMap { latest[$0.macPort]?.state }
            out.append(
                RunSettingEntry(
                    value: value, title: port?.title ?? RunSettingsText.middleCut(value),
                    removable: editable.contains(value),
                    note: state.map(RunSettingsText.portState) ?? RunSettingsText.noStateYet,
                    isProblem: state.map { $0.state == .inUse || $0.state == .failed } ?? false))
        }
        for value in editable where !running.contains(value) {
            out.append(
                RunSettingEntry(
                    value: value,
                    title: RunSettingPort(entry: value)?.title ?? RunSettingsText.middleCut(value),
                    removable: true, note: RunSettingsText.fromNextStart))
        }
        return out
    }

    /// Adds a typed host or address to a Firewall list and saves the whole list. A wrong form,
    /// a duplicate or one more than the limit is refused here, before the call; the daemon
    /// checks the form again and its refusal shows on the row.
    public func addEntry(_ key: RunSettingKey, _ text: String) async {
        guard canEdit(key), key != .ports, key != .networkBlockCountries, savingKey == nil
        else { return }
        rowErrors[key] = nil
        let entry = text.trimmingCharacters(in: .whitespaces)
        guard !entry.isEmpty else { return }
        if key == .agentMcpAllow {
            guard ProjectSettingLimits.isMcpServerName(entry) else {
                rowErrors[key] = RunSettingsText.notAnMcpName(entry)
                return
            }
            guard editableList(key).count < ProjectSettingLimits.maxMcpServers else {
                rowErrors[key] = RunSettingsText.tooManyMcp
                return
            }
        } else if key == .networkBlockAddresses {
            guard entry.utf8.count <= ProjectSettingLimits.maxEntryBytes,
                !ProjectSettingLimits.hasControl(entry),
                !entry.contains(where: \.isWhitespace)
            else {
                rowErrors[key] = RunSettingsText.notAnAddress(entry)
                return
            }
        } else if !ProjectSettingLimits.isHostPatternForm(entry) {
            rowErrors[key] = RunSettingsText.notAHost(entry)
            return
        }
        await append(key, entry)
    }

    /// Adds a country chosen from the list and saves the whole list.
    public func addCountry(_ code: String) async {
        let key = RunSettingKey.networkBlockCountries
        guard canEdit(key), savingKey == nil else { return }
        rowErrors[key] = nil
        guard RunSettingCountries.isCode(code) else {
            rowErrors[key] = RunSettingsText.notACountry(code)
            return
        }
        await append(key, code)
    }

    /// Adds a forwarded port from the two number fields; an empty Mac port is the guest port.
    public func addPort(macPort macText: String, guestPort guestText: String) async {
        let key = RunSettingKey.ports
        guard canEdit(key), savingKey == nil else { return }
        rowErrors[key] = nil
        let guestField = guestText.trimmingCharacters(in: .whitespaces)
        let macField = macText.trimmingCharacters(in: .whitespaces)
        guard let guest = Self.portNumber(guestField),
            macField.isEmpty || Self.portNumber(macField) != nil
        else {
            rowErrors[key] = RunSettingsText.notAPort
            return
        }
        let mac = Self.portNumber(macField) ?? guest
        guard mac >= PortForwardState.lowestMacPort else {
            rowErrors[key] = RunSettingsText.lowMacPort
            return
        }
        let list = editableList(key)
        guard !list.contains(where: { RunSettingPort(entry: $0)?.macPort == mac }) else {
            rowErrors[key] = RunSettingsText.duplicateMacPort(mac)
            return
        }
        await append(key, RunSettingPort(macPort: mac, guestPort: guest).entry)
    }

    // MARK: MCP allowlist (amendment C46)

    /// The state the MCP controls edit: the project's value, else the run's. Removing the last
    /// name saves an empty list (no server), as the blocked countries do.
    public var mcpAllowState: McpAllowState {
        guard let row = row(.agentMcpAllow) else { return .notSet }
        if let saved = row.projectValues { return McpAllowState(saved) }
        return McpAllowState(run: row)
    }

    /// Removes the key from the project: the agent loads every server of the project.
    public func allowAllMcpServers() async {
        let key = RunSettingKey.agentMcpAllow
        guard canEdit(key), savingKey == nil, row(key)?.projectValues != nil else { return }
        await perform(key) { client, runId in
            try await client.setProjectSetting(
                runId: runId, key: key.rawValue, value: nil, values: nil)
        }
    }

    /// Saves an empty list: no MCP server at all.
    public func allowNoMcpServer() async {
        let key = RunSettingKey.agentMcpAllow
        guard canEdit(key), savingKey == nil, mcpAllowState != .noServer else { return }
        await perform(key) { client, runId in
            try await client.setProjectSetting(
                runId: runId, key: key.rawValue, value: nil, values: [])
        }
    }

    /// Removes one entry of a Ports or Firewall list and saves the rest.
    public func removeEntry(_ key: RunSettingKey, _ value: String) async {
        guard canEdit(key), savingKey == nil else { return }
        rowErrors[key] = nil
        let current = editableList(key)
        let list = current.filter { $0 != value }
        guard list.count != current.count else { return }
        await saveList(key, list)
    }

    private func append(_ key: RunSettingKey, _ entry: String) async {
        var list = editableList(key)
        guard !list.contains(entry) else {
            rowErrors[key] = RunSettingsText.duplicateEntry(entry)
            return
        }
        guard list.count < Self.limit(of: key) else {
            rowErrors[key] = RunSettingsText.tooMany(Self.limit(of: key))
            return
        }
        list.append(entry)
        await saveList(key, list)
    }

    /// Saves a whole list. An empty list removes the key, except for the blocked countries,
    /// where `[]` is a saved value that lifts the default (protocol 17).
    private func saveList(_ key: RunSettingKey, _ list: [String]) async {
        let values: [String]? = list.isEmpty ? (key.keepsEmptyList ? [] : nil) : list
        await perform(key) { client, runId in
            try await client.setProjectSetting(
                runId: runId, key: key.rawValue, value: nil, values: values)
        }
    }

    private func entryTitle(key: RunSettingKey, _ value: String, countries: [RunSettingCountry])
        -> String
    {
        switch key {
        case .ports:
            return RunSettingPort(entry: value)?.title ?? RunSettingsText.middleCut(value)
        case .networkBlockCountries:
            return countries.first { $0.code == value }?.title ?? RunSettingsText.middleCut(value)
        default:
            return RunSettingsText.middleCut(value)
        }
    }

    /// A port number from 1 to 65535 in decimal digits, or nil.
    static func portNumber(_ text: String) -> Int? {
        guard !text.isEmpty, text.count <= 5, text.allSatisfy({ ("0"..."9").contains($0) }),
            let number = Int(text), (1...65535).contains(number)
        else { return nil }
        return number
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
            key: key, title: RunSettingsText.title(for: key),
            value: display(key: key, row: row, choices: choices),
            level: RunSettingsText.level(row.level),
            control: control(key: key, row: row, choices: choices),
            savedNext: savedNext(key: key, row: row, choices: choices), error: rowErrors[key],
            help: key == .contextAtAct ? AtActText.help : [])
    }

    private func display(key: RunSettingKey, row: RunSettingRow, choices: RunSettingChoices)
        -> String
    {
        if key == .agentMcpAllow { return McpAllowState(run: row).text }
        if key.isList { return listText(key: key, row.values ?? [], choices: choices) }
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
        case .agentModel:
            return SessionSettingsText.modelValue(value)
        case .agentEffort:
            return SessionSettingsText.agentValue(value)
        case .contextAtAct:
            return AtActText.word(value)
        default: break
        }
        return RunSettingsText.middleCut(value)
    }

    /// A list as one line: ports as `8080 → 3000`, countries by name, the rest cut in the
    /// middle.
    private func listText(key: RunSettingKey, _ items: [String], choices: RunSettingChoices)
        -> String
    {
        guard !items.isEmpty else { return RunSettingsText.none }
        return items.map { entryTitle(key: key, $0, countries: choices.countries) }
            .joined(separator: ", ")
    }

    private func savedNext(key: RunSettingKey, row: RunSettingRow, choices: RunSettingChoices)
        -> String?
    {
        if key == .agentMcpAllow {
            guard let saved = row.projectValues, McpAllowState(saved) != McpAllowState(run: row)
            else { return nil }
            return RunSettingsText.savedNext(McpAllowState(saved).text)
        }
        if key.isList {
            guard let saved = row.projectValues, saved != (row.values ?? []) else { return nil }
            return RunSettingsText.savedNext(listText(key: key, saved, choices: choices))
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
            return modelPicker(entries: choices.models, current: current)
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
                    RunSettingOption(
                        id: $0.rawValue,
                        title: SessionSettingsText.networkModeOption(
                            $0, agent: SessionSettingsText.agentName(id: agentId)))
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
        case .networkDeny, .networkTLSPassthrough:
            return .list(.hosts)
        case .networkBlockAddresses:
            return .list(.addresses)
        case .networkBlockCountries:
            return .list(.countries)
        case .ports:
            return .list(.ports)
        case .agentMcpAllow:
            return .list(.mcpServers)
        case .contextAtAct, .autoContext, .autoMemory, .autoModel, .autoProvider:
            guard
                case .choice(let options, let selection) = ContextSettingRows.control(
                    key: key, row: row)
            else { return .readOnly }
            return .picker(
                options: options.map {
                    RunSettingOption(
                        id: $0.id,
                        title: $0.available
                            ? $0.title : "\($0.title) (\(ContextTabText.unavailableShort))",
                        available: $0.available)
                },
                selection: selection)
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

    /// The Model picker: the session panel's options (task G-4), without "Other", whose form
    /// belongs to the panel.
    private func modelPicker(entries: [AgentModelEntry], current: String?) -> RunSettingControl {
        guard !entries.isEmpty else { return .readOnly }
        return .picker(
            options: SessionSettingsText.modelOptions(
                entries: entries, current: current, offersAuto: !entries.isEmpty
            )
            .filter { $0.id != SessionSettingsText.otherModelId }
            .map { RunSettingOption(id: $0.id, title: $0.title) },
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

/// The texts of the "Golden image for this project" row (premium plan E6c).
public enum GoldenChoiceText {
    public static let title = "Golden image for this project"
    public static let loadFailed = "Aviary could not read the golden images of this project."
    /// No call reads the saved choice back, so the row says what it can and cannot show.
    public static let help =
        "Which golden image a start of this agent in this project uses. Newest takes the newest "
        + "golden image; None takes the project or base image. Saved for the next start."
    public static let notRead = "The saved choice is not shown until you pick one here."

    public static func label(_ choice: CustomImageChoice) -> String {
        switch choice {
        case .newest: "Newest"
        case .none: "None"
        case .tag(let tag): "Tag \(tag.rawValue)"
        }
    }
}
