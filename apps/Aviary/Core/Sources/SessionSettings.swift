import AviaryKit
import Foundation
import Observation
import os

/// The three calls of the Session settings part (M5 rulings E31, E32, E34).
public protocol RunPolicyClient: Sendable {
    func runPolicy(runId: String) async throws -> RunPolicyReply
    /// Adds an allowed host to a live run (`allowRule`).
    func addHost(runId: String, ruleId: String, host: String) async throws -> AllowRuleReply
    func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply
    /// Switches the network mode of a live run (ruling E39).
    func setNetworkMode(runId: String, mode: NetworkMode) async throws -> SetNetworkModeReply
    /// Saves the agent's permission mode; it holds from the agent's next start (ruling E41).
    func setAgentPermissions(runId: String, mode: AgentPermissionMode) async throws
        -> SetAgentPermissionsReply
    /// Saves the agent's model and effort level for the run's project; they hold from the next
    /// start or Resume (ruling G3). Nil leaves a value alone, an empty string removes it.
    func setAgentModel(runId: String, model: String?, effort: String?) async throws
        -> SetAgentModelReply
}

/// The wording of the part, as plain text.
public enum SessionSettingsText {
    public static let networkFixed = "Fixed for this run"
    public static let permissionsNextStart = "Applies at the next start of the agent"
    /// What the two choices do. The stored values stay `ask` and `skip` (ruling E41).
    public static let permissionsHelp =
        "Ask each time: the agent asks before it runs a tool or edits a file. "
        + "Allow all: the agent runs tools and edits files without asking. It still cannot leave "
        + "the VM or pass the network rules."
    public static let openModeRow = "All hosts are allowed (open mode)"
    public static let permissionsFixed = "Fixed by open network mode"
    public static let networkKey = "Network"
    public static let permissionsKey = "Permissions"
    public static let modelKey = "Model"
    public static let effortKey = "Effort"
    /// The option that removes the stored value, so the agent uses its own default.
    public static let defaultChoice = "Default"
    public static let modelNextStart = "From the next start"

    /// A stored model or effort as shown; the value comes from the project file.
    public static func agentValue(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return defaultChoice }
        return EventRows.safe(value, limit: 64)
    }

    /// The options of a model or effort picker: Default (id ""), the daemon's list, and the
    /// stored value as its own entry when the list does not hold it.
    public static func agentOptions(
        list: [String], current: String?
    ) -> [(id: String, title: String)] {
        var ids = [""] + list.filter { !$0.isEmpty }
        if let current, !current.isEmpty, !ids.contains(current) { ids.append(current) }
        return ids.map { ($0, agentValue($0)) }
    }

    /// The last entry of the Model picker: it opens a field for any name (ruling H2).
    public static let otherChoice = "Other"
    /// The id of "Other". It holds a `*`, which no model name may hold, so it never meets a
    /// real name.
    public static let otherModelId = "*other"
    public static let otherModelTitle = "Other model"
    public static let otherModelPrompt = "Model name, such as claude-opus-5-5"
    public static let otherModelEmpty = "Type a model name."
    public static let otherModelInvalid =
        "A model name has 1 to 64 letters, digits, '.', '-', '_', '[' or ']' and does not "
        + "start with '-'."

    /// The entries of a definition's plain list of names, each with its short name
    /// (`ModelName`). Both pickers of a model read this, through `modelOptions(entries:)`.
    public static func modelEntries(list: [String]) -> [AgentModelEntry] {
        list.map { AgentModelEntry(value: $0, label: ModelName.short($0)) }
    }

    /// The id of the Auto choice (amendment C69): the value `run.agent.model` holds for it.
    public static let autoModelId = StartRunRequest.autoModel
    /// The title of the Auto choice.
    public static let autoModelChoice = "Auto (chosen on this Mac)"
    /// The effort's word while the model is Auto (amendment C75).
    public static let autoEffortWord = "Auto"

    /// The model as a step on a ladder of the agent's models, cheapest first (owner's request,
    /// 6 December 2026). Models of the same price share a step; a model with no price is left
    /// off. The ladder is drawn on `modelSteps` steps. `level` is nil when `current` is not on
    /// the ladder. Nil with fewer than two prices.
    public static func modelLadder(models: [String], current: String?)
        -> (level: Int?, count: Int)?
    {
        let outputs = Set(models.compactMap { ModelPrices.price(model: $0)?.output })
        let steps = outputs.sorted()
        guard steps.count >= 2 else { return nil }
        let level = current.flatMap { ModelPrices.price(model: $0)?.output }
            .flatMap { steps.firstIndex(of: $0) }
            .map { modelStep($0, of: steps.count) }
        return (level, modelSteps)
    }

    /// The steps the model bar always has, like the effort bar (owner's request, 6 December
    /// 2026).
    public static let modelSteps = 5

    /// Price step `index` of `count` placed on the `modelSteps` steps: the cheapest model fills
    /// one step and the costliest fills all of them.
    static func modelStep(_ index: Int, of count: Int) -> Int {
        guard count > 1 else { return modelSteps - 1 }
        let scaled = Double(index * (modelSteps - 1)) / Double(count - 1)
        return Int(scaled.rounded())
    }

    /// The model's name in the panel (owner's request, 6 December 2026): a set model by its
    /// short name ("Fable 5.2"); Auto as the word alone, since the steps show the model it
    /// chose; Default as the word alone too, its steps showing the model the run uses.
    /// `running` is a short name already.
    public static func modelShownName(setting: String?, running: String?) -> String {
        guard let setting, !setting.isEmpty else {
            // Default is the word alone too: the steps show the model the run uses, and the
            // longer "Default · Fable" did not fit the box (owner's test, 6 December 2026).
            return defaultChoice
        }
        guard setting == autoModelId else { return ModelName.short(setting) }
        // Auto is the word alone: the steps show which model it chose (owner's request).
        return "Auto"
    }

    /// The model's label while it is Auto: "Auto · Sonnet 5.5", or "Auto" before the pick.
    public static func autoModelLabel(chosen: String?) -> String {
        chosen.map { "Auto · \($0)" } ?? "Auto"
    }

    /// The options of the Model picker from a read list (plan rulings I1 and K1): Default,
    /// Auto when `offersAuto` (amendment C69), the list's entries with their labels and the
    /// agent's own value beside, the stored name as itself when the list does not hold it, and
    /// "Other" last. The list's `default` never reaches here; Default stands for it. The id is
    /// the agent's value, unchanged. `offersAuto` is false for an agent whose definition lists
    /// no models (Codex today), so Auto has nothing to pick from.
    public static func modelOptions(
        entries: [AgentModelEntry], current: String?, offersAuto: Bool = false
    ) -> [(id: String, title: String)] {
        var out: [(id: String, title: String)] = [("", defaultChoice)]
        var seen: Set<String> = [""]
        if offersAuto {
            out.append((autoModelId, autoModelChoice))
            seen.insert(autoModelId)
        }
        for entry in entries where !entry.value.isEmpty && !seen.contains(entry.value) {
            seen.insert(entry.value)
            out.append((entry.value, modelEntryTitle(entry)))
        }
        if let current, !current.isEmpty, !seen.contains(current) {
            out.append((current, modelValue(current)))
        }
        out.append((otherModelId, otherChoice))
        return out
    }

    /// A stored model as shown: its short name (task G-2), or Default when none is stored.
    public static func modelValue(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return defaultChoice }
        if value == autoModelId { return autoModelChoice }
        return ModelName.short(value)
    }

    /// One entry as the picker shows it (task G-2 of the premium plan, which replaces the value
    /// in brackets of ruling K1): the short name when the value is a model id with a version,
    /// else the agent's label, else the short name of the value. The label is already plain
    /// text and the value passed the name pattern.
    public static func modelEntryTitle(_ entry: AgentModelEntry) -> String {
        if ModelName.hasVersion(entry.value) || entry.label.isEmpty {
            return ModelName.short(entry.value)
        }
        return entry.label
    }

    /// Whether a text is a model name by the daemon's own pattern (amendment C33): 1 to 64
    /// ASCII letters, digits, `.`, `-`, `_`, `[` or `]`, not starting with `-`. Nothing is
    /// trimmed.
    public static func isModelName(_ name: String) -> Bool {
        // Byte by byte, as the daemon checks: a comparison of characters would let a sign such
        // as U+212A (Kelvin) pass as `K`.
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, bytes.count <= 64, bytes[0] != UInt8(ascii: "-") else {
            return false
        }
        return bytes.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"),
                UInt8(ascii: "_"), UInt8(ascii: "["), UInt8(ascii: "]"):
                true
            default: false
            }
        }
    }

    // MARK: Where the model list came from (plan ruling I1)

    public static let modelListKey = "Model list"
    public static let modelListFromClaudeCode = "From Claude Code on this Mac"
    public static let modelListBuiltIn = "Built-in list"
    public static let modelListRefresh = "Refresh"

    /// The caption under the pickers.
    public static func modelListCaption(_ source: AgentModelListSource) -> String {
        switch source {
        case .claudeCode: modelListFromClaudeCode
        case .builtIn: modelListBuiltIn
        }
    }

    /// The caption under the pickers, naming the version the list came from when it is known
    /// (plan ruling K1), such as "From Claude Code 2.1.326 on this Mac".
    public static func modelListCaption(_ list: AgentModelList) -> String {
        guard list.source == .claudeCode,
            let version = list.version.flatMap(AgentModelCatalog.programVersion)
        else { return modelListCaption(list.source) }
        return "From Claude Code " + version + " on this Mac"
    }

    /// The tooltip of the caption: why the built-in list shows.
    public static func modelListReason(_ source: AgentModelListSource) -> String {
        switch source {
        case .claudeCode:
            "The models Claude Code on this Mac offers for your login."
        case .builtIn(.asking):
            "Asking Claude Code on this Mac for its models."
        case .builtIn(.notInstalled):
            "Claude Code is not installed on this Mac."
        case .builtIn(.timedOut):
            "Claude Code on this Mac did not answer within 20 seconds."
        case .builtIn(.unreadable):
            "The answer of Claude Code on this Mac could not be read."
        case .builtIn(.failed):
            "Claude Code on this Mac could not be asked."
        }
    }

    public static func agentPermissionMode(_ mode: AgentPermissionMode) -> String {
        switch mode {
        case .ask: "Ask each time"
        case .acceptEdits: "Accept edits"
        case .skip: "Allow all"
        }
    }

    /// The one sentence a switch of the network mode asks about.
    public static func networkConfirmation(for mode: NetworkMode) -> String {
        switch mode {
        case .open: "Every host becomes reachable for this run."
        case .allowlist: "Open connections outside the rules are closed."
        case .blocked:
            "Only the agent's own service stays reachable. Every other connection is closed."
        case .agentMcp:
            "Only the agent's own service and its MCP servers stay reachable. Every other "
                + "connection is closed."
        }
    }

    public static let networkModes: [NetworkMode] = [.allowlist, .open, .blocked]

    /// The picker's title of a mode (amendment C65). Blocked names the agent when it is known,
    /// such as "Blocked: only Claude Code's own service".
    public static func networkModeOption(_ mode: NetworkMode, agent: String?) -> String {
        guard mode == .blocked else { return networkMode(mode) }
        let name = agent.map { EventRows.safe($0, limit: 40) }.flatMap { $0.isEmpty ? nil : $0 }
        return "Blocked: only " + (name.map { $0 + "'s" } ?? "the agent's") + " own service"
    }

    /// The name of a built-in agent by its id, or nil for another agent.
    public static func agentName(id: String?) -> String? {
        switch id {
        case "claude-code": "Claude Code"
        case "codex": "Codex"
        case "droid": "Droid"
        default: nil
        }
    }

    /// The permission mode the agent was started with (amendment C66), or nil for a run
    /// recorded before it was kept.
    public static func startedWith(_ mode: AgentPermissionMode?) -> String? {
        mode.map { "Started with: " + agentPermissionMode($0) }
    }

    /// The permission mode the next start of the agent takes (amendment C66).
    public static func nextStart(_ mode: AgentPermissionMode) -> String {
        "Next start: " + agentPermissionMode(mode)
    }

    /// The live mode the agent's hook reported last (amendment C66, tier 2).
    public static func now(_ mode: AgentLiveMode) -> String {
        "Now: " + mode.label
    }

    /// A live set typed its presses and no report has answered yet (amendment C66, tier 2).
    /// It never claims the change worked.
    public static func waiting(_ mode: AgentLiveMode) -> String {
        "Asked for \(mode.label), waiting for the agent to confirm."
    }

    /// A live set was answered with another mode than the one asked for (review point 5).
    public static func notTaken(_ mode: AgentLiveMode) -> String {
        "The change did not take: the agent is in \(mode.label)."
    }

    /// Why the mode shown can differ from the one the agent uses now (amendment C66).
    public static let permissionsShiftTab =
        "The agent can change its own mode with shift+tab in its terminal."
    /// The modes the picker offers. The daemon takes no `acceptEdits` (nothing backs it), so it
    /// is only shown when a reply carries it.
    public static let permissionModes: [AgentPermissionMode] = [.ask, .skip]

    /// The picker's options for a run whose mode is `current`.
    public static func permissionOptions(current: AgentPermissionMode) -> [AgentPermissionMode] {
        permissionModes.contains(current) ? permissionModes : permissionModes + [current]
    }

    public static func networkMode(_ mode: NetworkMode) -> String {
        switch mode {
        case .allowlist: "Allowlist"
        case .open: "Open"
        case .blocked: "Blocked"
        case .agentMcp: "Agent and its MCP servers only"
        }
    }

    public static func filesystemMode(_ mode: FilesystemMode) -> String {
        switch mode {
        case .isolated: "Isolated"
        case .direct: "Direct"
        }
    }

    public static func changeApplyMode(_ mode: ChangeApplyMode) -> String {
        switch mode {
        case .manual: "Manual"
        case .automatic: "Automatic"
        }
    }

    /// The lines above the rules. Credential slots are shown by name only.
    public static func lines(_ policy: RunPolicyReply) -> [SessionLine] {
        var out = [
            SessionLine(key: "Profile", value: EventRows.safe(policy.profile, limit: 80)),
            SessionLine(key: networkKey, value: networkMode(policy.networkMode)),
            SessionLine(key: "Files", value: filesystemMode(policy.filesystemMode)),
        ]
        if let apply = policy.changeApplyMode {
            out.append(SessionLine(key: "Changes", value: changeApplyMode(apply)))
        }
        let slots = policy.credentialSlots.map { EventRows.safe($0, limit: 64) }
        out.append(
            SessionLine(
                key: "Credentials", value: slots.isEmpty ? "None" : slots.joined(separator: ", ")))
        out.append(
            SessionLine(
                key: permissionsKey, value: agentPermissionMode(policy.agentPermissionMode)))
        if policy.agentModels != nil {
            out.append(SessionLine(key: modelKey, value: modelValue(policy.agentModel)))
        }
        if policy.agentEffortLevels != nil {
            out.append(SessionLine(key: effortKey, value: agentValue(policy.agentEffort)))
        }
        return out
    }

    /// One row of the Allowed part: equal rules are shown once, and the row keeps the ids of all
    /// of them, so a removal takes each one out.
    public struct MergedRule: Equatable, Sendable {
        public let ids: [String]
        public let title: String
        public let detail: String?
        public let hasCredential: Bool
        /// Every rule of the row was added during the run.
        public let addedDuringRun: Bool
        /// Every rule of the row can be removed.
        public let removable: Bool
    }

    /// Rules with the same host, port, methods, paths and credential are one row.
    public static func mergedRules(_ rules: [RunPolicyRule]) -> [MergedRule] {
        struct Key: Hashable {
            let host: String
            let port: Int?
            let methods: [String]
            let paths: [String]
            let credential: Bool
        }
        var order: [Key] = []
        var groups: [Key: [RunPolicyRule]] = [:]
        for rule in rules {
            let key = Key(
                host: rule.host.lowercased(), port: rule.port,
                methods: Set(rule.methods.map { $0.uppercased() }).sorted(),
                paths: Set(rule.paths).sorted(), credential: rule.hasCredential)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(rule)
        }
        return order.map { key in
            let group = groups[key] ?? []
            let first = group[0]
            return MergedRule(
                ids: group.map(\.id), title: ruleTitle(first), detail: ruleDetail(first),
                hasCredential: key.credential, addedDuringRun: group.allSatisfy(\.addedDuringRun),
                removable: group.allSatisfy(\.removable))
        }
    }

    /// "api.example.com:443", or just the host when the rule has no port.
    public static func ruleTitle(_ rule: RunPolicyRule) -> String {
        let host = EventRows.safe(rule.host, limit: 255)
        return rule.port.map { "\(host):\($0)" } ?? host
    }

    /// Methods and paths of a rule, when it has any: "GET, POST · /v1/*".
    public static func ruleDetail(_ rule: RunPolicyRule) -> String? {
        var parts: [String] = []
        if !rule.methods.isEmpty {
            parts.append(rule.methods.map { EventRows.safe($0, limit: 16) }.joined(separator: ", "))
        }
        if !rule.paths.isEmpty {
            parts.append(rule.paths.map { EventRows.safe($0, limit: 120) }.joined(separator: ", "))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    /// The price of `model` against the cheapest model of the agent's price table (ruling
    /// G11): its price divided by the lowest price. Nil when the table is empty, does not hold
    /// the model, or holds a price that is not a positive number; then no cost mark shows.
    public static func modelCostFactor(model: String?, prices: [String: Double]) -> Double? {
        guard let model, let price = prices[model],
            prices.values.allSatisfy({ $0.isFinite && $0 > 0 }),
            let lowest = prices.values.min()
        else { return nil }
        return price / lowest
    }

    /// The place of `effort` among the agent's effort levels, from 0 (ruling G11). Nil for
    /// Default (no effort stored) and for a stored effort the list does not hold.
    public static func effortIndex(_ effort: String?, levels: [String]) -> Int? {
        guard let effort, !effort.isEmpty else { return nil }
        return levels.firstIndex(of: effort)
    }
}

/// What the Session settings part of one run shows and does. It reads the policy from the
/// daemon and changes it only through the daemon: a change shows after the policy is read
/// again, never before.
@MainActor @Observable
public final class SessionSettingsModel {
    public private(set) var policy: RunPolicyReply?
    /// The error of the last failed load or change, as one sentence; nil when there is none.
    public private(set) var errorText: String? {
        didSet {
            if errorText != nil { failures += 1 }
            AppLog.showed(errorText, on: "SessionSettings")
        }
    }
    /// How many failures were set, so the same one twice shows its toast again.
    public private(set) var failures = 0
    public private(set) var isBusy = false
    /// The text of the host field.
    public var hostInput = ""

    public static let loadFailed = "The session settings could not be read."
    public static let changeFailed = "The change could not be made."
    public static let refreshFailed = "The change was made, but the list could not be refreshed."

    @ObservationIgnored private let client: any RunPolicyClient
    @ObservationIgnored public let runId: String
    @ObservationIgnored private var loading = false
    @ObservationIgnored private let catalog: AgentModelCatalog?

    /// `catalog` reads the Model picker's list from the agent on this Mac (plan ruling I1); nil
    /// keeps the daemon's list.
    public init(
        client: any RunPolicyClient, runId: String,
        catalog: AgentModelCatalog? = AgentModelCatalog.shared,
        agentId: String? = nil, startPermissionMode: AgentPermissionMode? = nil,
        permissionMode: AgentLiveMode? = nil, permissionModeAsked: AgentLiveMode? = nil
    ) {
        self.client = client
        self.runId = runId
        self.catalog = catalog
        self.agentId = agentId
        self.startPermissionMode = startPermissionMode
        self.permissionMode = permissionMode
        self.permissionModeAsked = permissionModeAsked
    }

    /// The live mode the agent's hook reported last (amendment C66, tier 2); nil when none
    /// did, and the panel keeps the tier 1 wording.
    public var permissionMode: AgentLiveMode?
    /// The mode a live set asked for that no report answered yet.
    public var permissionModeAsked: AgentLiveMode?
    /// Why the last change did not move the agent's live mode; nil when it did or none was made.
    public private(set) var liveRefusal: String?

    /// The mode the last live set of this panel asked for, until the daemon's wait for it
    /// ended.
    private var liveAskedLast: AgentLiveMode?
    /// The reported mode when the wait of the last live set ended on another mode than the
    /// one asked for; nil otherwise.
    public private(set) var liveNotTaken: AgentLiveMode?

    /// Takes the live mode of a newer summary of the run. When the wait of the last live set
    /// ended (a report, or the next turn's end) on another mode, the panel says so.
    public func update(from run: RunSummary) {
        permissionMode = run.permissionMode
        permissionModeAsked = run.permissionModeAsked
        guard run.permissionModeAsked == nil, let asked = liveAskedLast else { return }
        liveAskedLast = nil
        liveNotTaken = run.permissionMode.flatMap { $0 == asked ? nil : $0 }
    }

    /// The run's agent, for the Blocked option's title (amendment C65).
    @ObservationIgnored public let agentId: String?
    /// The permission mode the agent was started with (amendment C66); nil for an old run.
    public var startPermissionMode: AgentPermissionMode?

    /// The two permission facts the panel shows (amendment C66): what the agent was started
    /// with, when known, and what its next start takes, with the shift+tab note.
    public static func permissionFacts(
        started: AgentPermissionMode?, next: AgentPermissionMode,
        now: AgentLiveMode? = nil, asked: AgentLiveMode? = nil,
        notTaken: AgentLiveMode? = nil, refusal: String? = nil
    ) -> String {
        var out: [String] = []
        if let now { out.append(SessionSettingsText.now(now)) }
        if let asked { out.append(SessionSettingsText.waiting(asked)) }
        if let notTaken { out.append(SessionSettingsText.notTaken(notTaken)) }
        if let refusal { out.append(refusal) }
        if let started = SessionSettingsText.startedWith(started) { out.append(started) }
        out.append(SessionSettingsText.nextStart(next))
        out.append(SessionSettingsText.permissionsShiftTab)
        return out.joined(separator: "\n")
    }

    /// The list read from the agent, once it has answered; nil before.
    public private(set) var readModelList: AgentModelList?
    /// Whether the list is being read now.
    public private(set) var isReadingModelList = false

    /// Whether the Model picker's list comes from the catalog: the run's agent is the one whose
    /// definition names the reader. Spec is silent: the policy reply names no agent, so the agent
    /// is known by its definition's own `models` list, which the daemon sends.
    public var usesModelCatalog: Bool {
        guard let catalog, let models = policy?.agentModels else { return false }
        return models == catalog.fallbackModels
    }

    /// The list the Model picker shows now, and where it came from: the read list once it is
    /// there, the definition's own list meanwhile. Nil when the catalog does not apply.
    public var modelList: AgentModelList? {
        guard usesModelCatalog, let catalog else { return nil }
        return readModelList ?? catalog.fallback(.asking)
    }

    /// True when the Model picker offers Auto (amendment C69): the definition lists models.
    public var offersAutoModel: Bool { !(policy?.agentModels ?? []).isEmpty }

    /// The Model picker's options.
    public var modelOptions: [(id: String, title: String)] {
        if let modelList {
            return SessionSettingsText.modelOptions(
                entries: modelList.entries, current: policy?.agentModel,
                offersAuto: offersAutoModel)
        }
        return SessionSettingsText.modelOptions(
            entries: modelEntries, current: policy?.agentModel, offersAuto: offersAutoModel)
    }

    /// The one list of models (task G-4): the list read from the agent when the catalog applies,
    /// else the definition's own names. The session panel and the run's Settings tab both offer
    /// this list.
    public var modelEntries: [AgentModelEntry] {
        modelList?.entries ?? SessionSettingsText.modelEntries(list: policy?.agentModels ?? [])
    }

    /// Asks the catalog for the list. The catalog asks the agent once per start of the app and
    /// again when `refresh` is true; a second call while one is running does nothing.
    public func loadModelList(refresh: Bool = false) async {
        guard usesModelCatalog, let catalog, !isReadingModelList else { return }
        if !refresh, readModelList != nil { return }
        isReadingModelList = true
        defer { isReadingModelList = false }
        readModelList = await catalog.list(refresh: refresh)
    }

    /// Controls show only while the daemon says the numbers come from a live run.
    public var canChange: Bool { policy?.live == true }

    /// Whether the network mode can be switched on this run.
    public var canSwitchNetwork: Bool { canChange && policy?.networkModeChangeable == true }

    /// Whether the agent's permission mode can be set. It only saves the project's setting, so
    /// it works for an ended run too; open network mode fixes it.
    public var canSetPermissions: Bool { policy?.agentPermissionsFixedByOpenMode == false }

    /// Whether the model picker shows: the agent's definition names a way to pass a model. It
    /// only saves the project's setting, so it works for an ended run too.
    public var canSetModel: Bool { policy?.agentModels != nil }

    /// Whether the effort picker shows: the agent's definition lists effort levels.
    public var canSetEffort: Bool { policy?.agentEffortLevels != nil }

    /// A network mode the person picked and has not yet confirmed. The picker still shows the
    /// run's own mode until the daemon has answered and the policy was read again.
    public private(set) var pendingNetworkMode: NetworkMode?
    /// One line per network switch, so a switch that did nothing shows in the log.
    static let log = Logger(subsystem: "com.iraven.aviary", category: "session-settings")

    /// The host the person typed, or the reason it cannot be sent.
    public enum HostCheck: Equatable, Sendable {
        case valid(String)
        case invalid(String)
    }

    /// Checks a host before it is sent: not empty, no spaces, no scheme, no path. A leading
    /// `*.` is allowed (spec 10.4). The result is in lower case.
    public static func check(host raw: String) -> HostCheck {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.isEmpty { return .invalid("Type a host name.") }
        if host.contains("://") {
            return .invalid("Give the host only, without http:// or https://.")
        }
        if host.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return .invalid("A host name has no spaces.")
        }
        if host.contains("/") || host.contains("?") || host.contains("#") {
            return .invalid("Give the host only, without a path.")
        }
        if host.contains(":") || host.contains("@") {
            return .invalid("Give the host name only, without a port or a user.")
        }
        let name = host.hasPrefix("*.") ? String(host.dropFirst(2)) : host
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-._")
        if name.isEmpty || name.count > 253 || name.contains("*")
            || !name.allSatisfy({ allowed.contains($0) }) || name.hasPrefix(".")
        {
            return .invalid("That is not a host name.")
        }
        return .valid(host)
    }

    /// The longest rule id the app makes (the daemon's check is `^[a-z][a-z0-9-]*$`).
    public static let maxRuleIdLength = 63

    /// The id a rule for `host` gets. It follows the daemon's check for rule ids: a lower case
    /// letter first, then lower case letters, digits and hyphens. Two hosts never share an id:
    /// when a character had to be replaced (a dot, a star) or the name was cut, a short stable
    /// hash of the whole host is added.
    public static func ruleId(forHost host: String) -> String {
        let lower = host.lowercased()
        var name = ""
        var changed = false
        for ch in lower.unicodeScalars {
            let plain = (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9")
            if plain {
                name.unicodeScalars.append(ch)
            } else if ch == "-" && name.last != "-" && !name.isEmpty {
                name.append("-")
            } else {
                changed = true
                if name.last != "-" && !name.isEmpty { name.append("-") }
            }
        }
        while name.last == "-" { name.removeLast() }
        if name != lower { changed = true }
        let suffix = "-" + hash(of: lower)
        var id = "allow-" + name
        if changed || id.count > maxRuleIdLength {
            id = String(id.prefix(maxRuleIdLength - suffix.count))
            while id.last == "-" { id.removeLast() }
            id += suffix
        }
        return id
    }

    /// Ten hex digits of the 64 bit FNV-1a hash of the text: short and the same on every run.
    static func hash(of text: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x0000_0100_0000_01b3
        }
        let hex = String(value, radix: 16)
        return String(String(repeating: "0", count: 16 - hex.count) + hex).prefix(10).description
    }

    /// Reads the policy. A second call while one is running does nothing.
    public func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            policy = try await client.runPolicy(runId: runId)
            errorText = nil
        } catch {
            errorText = Self.describe(error, fallback: Self.loadFailed)
        }
    }

    /// Adds the host in the field to the run. The field is cleared and the list changes only
    /// after the daemon accepted it and the policy was read again.
    public func addHost() async {
        guard canChange, !isBusy else { return }
        switch Self.check(host: hostInput) {
        case .invalid(let reason):
            errorText = reason
        case .valid(let host):
            isBusy = true
            defer { isBusy = false }
            do {
                _ = try await client.addHost(
                    runId: runId, ruleId: Self.ruleId(forHost: host), host: host)
            } catch {
                errorText = Self.describe(error, fallback: Self.changeFailed)
                return
            }
            hostInput = ""
            await reload()
        }
    }

    /// The person picked a network mode: it waits for one confirmation.
    public func requestNetworkMode(_ mode: NetworkMode) {
        guard canSwitchNetwork, !isBusy, mode != policy?.networkMode else { return }
        pendingNetworkMode = mode
    }

    public func cancelNetworkMode() { pendingNetworkMode = nil }

    /// Sends the confirmed switch; the mode shows only after the reload.
    ///
    /// The dialog's button passes the mode it showed: SwiftUI dismisses the dialog, and so calls
    /// `cancelNetworkMode()`, before the button's task runs, so the pending mode is gone by then.
    public func confirmNetworkMode(_ shown: NetworkMode? = nil) async {
        guard let mode = shown ?? pendingNetworkMode else {
            Self.log.notice("network switch skipped: no mode")
            return
        }
        pendingNetworkMode = nil
        guard canSwitchNetwork, !isBusy else {
            Self.log.notice(
                "network switch to \(mode.rawValue, privacy: .public) skipped: busy \(self.isBusy, privacy: .public)"
            )
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await client.setNetworkMode(runId: runId, mode: mode)
            Self.log.notice("network switch to \(mode.rawValue, privacy: .public) sent")
        } catch {
            errorText = Self.describe(error, fallback: Self.changeFailed)
            Self.log.notice("network switch to \(mode.rawValue, privacy: .public) failed")
            return
        }
        await reload()
    }

    /// Saves the agent's permission mode; it shows only after the reload.
    public func setAgentPermissions(_ mode: AgentPermissionMode) async {
        guard canSetPermissions, !isBusy, mode != policy?.agentPermissionMode else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let reply = try await client.setAgentPermissions(runId: runId, mode: mode)
            liveRefusal = reply.liveRefusal
            if let asked = reply.liveAsked {
                permissionModeAsked = asked
                liveAskedLast = asked
                liveNotTaken = nil
            }
        } catch {
            errorText = Self.describe(error, fallback: Self.changeFailed)
            return
        }
        await reload()
    }

    /// Saves the agent's model; "" removes it. Only the model is sent. The picker shows the new
    /// value only after the reload, so on a refusal it stays on the stored one.
    public func setAgentModel(_ model: String) async {
        guard canSetModel, !isBusy, model != SessionSettingsText.otherModelId,
            model != (policy?.agentModel ?? "")
        else { return }
        await sendAgentModel(model: model, effort: nil)
    }

    /// Whether the field for a model outside the list is open (the person picked "Other").
    public private(set) var isEnteringOtherModel = false
    /// The text of the field for a model outside the list.
    public var otherModelInput = ""
    /// The reason the typed name cannot be sent, shown in the field's sheet; nil when none.
    public private(set) var otherModelError: String?

    /// The id the Model picker shows: "Other" while its field is open, else the stored name.
    public var modelSelection: String {
        isEnteringOtherModel ? SessionSettingsText.otherModelId : (policy?.agentModel ?? "")
    }

    /// Checks a model name before it is sent, with the daemon's own pattern (amendment C33):
    /// 1 to 64 ASCII letters, digits, `.`, `-`, `_`, `[` or `]`, not starting with `-`.
    /// Spaces around the name are dropped.
    public static func check(modelName raw: String) -> HostCheck {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .invalid(SessionSettingsText.otherModelEmpty) }
        guard SessionSettingsText.isModelName(name)
        else { return .invalid(SessionSettingsText.otherModelInvalid) }
        return .valid(name)
    }

    /// The person picked an entry of the Model picker. "Other" opens the field; any other entry
    /// closes it and is saved.
    public func pickModel(_ id: String) async {
        guard canSetModel else { return }
        if id == SessionSettingsText.otherModelId {
            otherModelInput = ""
            otherModelError = nil
            isEnteringOtherModel = true
            return
        }
        isEnteringOtherModel = false
        otherModelError = nil
        await setAgentModel(id)
    }

    /// Closes the field without sending; the picker goes back to the stored name.
    public func cancelOtherModel() {
        isEnteringOtherModel = false
        otherModelInput = ""
        otherModelError = nil
    }

    /// Sends the typed name when it passes the check. The field closes once the daemon took it
    /// and the policy was read again; a check failure or a refusal keeps it open with the
    /// sentence.
    public func submitOtherModel() async {
        guard canSetModel, !isBusy else { return }
        switch Self.check(modelName: otherModelInput) {
        case .invalid(let reason):
            otherModelError = reason
        case .valid(let name):
            otherModelError = nil
            if name != (policy?.agentModel ?? "") {
                await sendAgentModel(model: name, effort: nil)
                if policy?.agentModel != name {
                    otherModelError = errorText ?? Self.changeFailed
                    return
                }
            }
            cancelOtherModel()
        }
    }

    /// Saves the agent's effort level; "" removes it. Only the effort is sent.
    public func setAgentEffort(_ effort: String) async {
        guard canSetEffort, !isBusy, effort != (policy?.agentEffort ?? "") else { return }
        await sendAgentModel(model: nil, effort: effort)
    }

    private func sendAgentModel(model: String?, effort: String?) async {
        isBusy = true
        defer { isBusy = false }
        do {
            _ = try await client.setAgentModel(runId: runId, model: model, effort: effort)
        } catch {
            errorText = Self.describe(error, fallback: Self.changeFailed)
            return
        }
        await reload()
    }

    /// Takes a rule out of the run. Only a rule the daemon marked removable is sent.
    public func remove(ruleId: String) async { await remove(ruleIds: [ruleId]) }

    /// Takes out every rule of a merged row, one after the other. Nothing is sent unless all of
    /// them are removable. On a refusal it stops, shows the daemon's sentence and reads the
    /// policy again, so what was removed before the refusal shows too.
    public func remove(ruleIds: [String]) async {
        guard canChange, !isBusy, !ruleIds.isEmpty,
            ruleIds.allSatisfy({ id in
                policy?.rules.first(where: { $0.id == id })?.removable == true
            })
        else { return }
        isBusy = true
        defer { isBusy = false }
        for ruleId in ruleIds {
            do {
                _ = try await client.removeRule(runId: runId, ruleId: ruleId)
            } catch {
                let message = Self.describe(error, fallback: Self.changeFailed)
                await reload()
                errorText = message
                return
            }
        }
        await reload()
    }

    /// Whether the button "Allow all hosts" shows: an allowlist run whose mode can be switched.
    public var canAllowAll: Bool { canSwitchNetwork && policy?.networkMode == .allowlist }

    /// "Allow all hosts" is the switch to open mode, with the same confirmation.
    public func allowAllHosts() { requestNetworkMode(.open) }

    /// The hosts an agent needs to install packages in any common language, the VM's own
    /// Ubuntu packages, and code from GitHub, GitLab and Bitbucket (owner's requests, 7 and 8
    /// December 2026). The button adds them as ordinary rules of the run, one rule per host.
    public static let packageRegistries = [
        // Python
        "pypi.org", "files.pythonhosted.org", "conda.anaconda.org", "repo.anaconda.com",
        // JavaScript and TypeScript
        "registry.npmjs.org", "registry.yarnpkg.com", "repo.yarnpkg.com", "nodejs.org",
        "jsr.io", "npm.jsr.io", "deno.land", "dl.deno.land", "bun.sh",
        // Rust
        "crates.io", "index.crates.io", "static.crates.io", "static.rust-lang.org", "sh.rustup.rs",
        // Go
        "proxy.golang.org", "sum.golang.org", "go.dev", "dl.google.com", "gopkg.in",
        // Ruby
        "rubygems.org", "index.rubygems.org",
        // PHP
        "packagist.org", "repo.packagist.org", "getcomposer.org",
        // Java and Kotlin
        "repo.maven.apache.org", "repo1.maven.org", "plugins.gradle.org", "services.gradle.org",
        "downloads.gradle.org",
        // .NET
        "api.nuget.org", "globalcdn.nuget.org", "builds.dotnet.microsoft.com", "dot.net",
        // Dart, Elixir, Haskell, Swift, R, Perl
        "pub.dev", "storage.googleapis.com", "hex.pm", "repo.hex.pm", "builds.hex.pm",
        "hackage.haskell.org", "downloads.haskell.org", "download.swift.org",
        "cloud.r-project.org", "cran.r-project.org", "cpan.metacpan.org",
        // The VM's own packages (Ubuntu 24.04)
        "archive.ubuntu.com", "security.ubuntu.com", "ports.ubuntu.com", "ppa.launchpadcontent.net",
        // GitHub
        "github.com", "api.github.com", "codeload.github.com", "*.githubusercontent.com",
        "ghcr.io",
        // GitLab and Bitbucket
        "gitlab.com", "registry.gitlab.com", "bitbucket.org", "api.bitbucket.org",
    ]

    /// The registries the run does not allow yet, in the order of `packageRegistries`.
    public var missingRegistries: [String] {
        let ids = Set(policy?.rules.map(\.id) ?? [])
        return Self.packageRegistries.filter { !ids.contains(Self.ruleId(forHost: $0)) }
    }

    /// Whether the button "Allow package registries" shows: an allowlist run that can change
    /// and lacks at least one of them.
    public var canAllowRegistries: Bool {
        canChange && policy?.networkMode == .allowlist && !missingRegistries.isEmpty
    }

    /// Adds every missing registry, one rule each. The first refusal stops the rest and shows.
    public func allowPackageRegistries() async {
        guard canAllowRegistries, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        for host in missingRegistries {
            do {
                _ = try await client.addHost(
                    runId: runId, ruleId: Self.ruleId(forHost: host), host: host)
            } catch {
                await reload()
                errorText = Self.describe(error, fallback: Self.changeFailed)
                return
            }
        }
        await reload()
    }

    private func reload() async {
        do {
            policy = try await client.runPolicy(runId: runId)
            errorText = nil
        } catch {
            errorText = Self.refreshFailed
        }
    }

    private static func describe(_ error: Error, fallback: String) -> String {
        if let e = error as? AviaryError, !e.message.isEmpty {
            return EventRows.safe(e.message, limit: 240)
        }
        return fallback
    }
}

/// One choice of the context size control (amendment C70): the agent's own default, the size
/// Aviary sets at start from the last completed run (`auto.context = apply`, amendment C50), or
/// a number of tokens.
public enum ContextSizeChoice: Equatable, Sendable {
    case agentDefault
    case aviaryDecides
    case tokens(Int)

    /// The three kinds, in the order the control offers them.
    public enum Kind: String, CaseIterable, Sendable, Identifiable {
        case agentDefault
        case aviaryDecides
        case number

        public var id: String { rawValue }
    }

    public var kind: Kind {
        switch self {
        case .agentDefault: .agentDefault
        case .aviaryDecides: .aviaryDecides
        case .tokens: .number
        }
    }
}

/// One project setting the size control writes.
public struct ContextSizeWrite: Equatable, Sendable {
    public let key: RunSettingKey
    public let value: String

    public init(_ key: RunSettingKey, _ value: String) {
        self.key = key
        self.value = value
    }
}

/// The pure part of the context size control (amendment C70): the texts, the choice the saved
/// values give, and the keys a choice writes. No new mechanism: "Aviary decides" is
/// `run.context.size = auto` with `auto.context = apply` at the project level.
public enum ContextSizeChoices {
    public static let agentDefaultTitle = "Agent default"
    public static let aviaryDecidesTitle = "Aviary decides (from the last run)"
    public static let numberTitle = "A number of tokens"
    /// Shown instead of the control for an agent whose definition has no `context` size keys.
    public static let notAvailable = "Not available for this agent"
    /// The help under the control.
    public static let help =
        "The size holds from the next start. Agent default passes no size; Aviary decides sets "
        + "it at the start from the last completed run of this project, with Undo; a number "
        + "is passed as it is."
    /// The level of `auto.context` that lets Aviary set the size at start.
    public static let applyLevel = "apply"
    /// Spec is silent: the level written when a choice leaves "Aviary decides". `suggest` keeps
    /// the advice in view and changes nothing without a click.
    public static let leaveApplyLevel = "suggest"

    /// The sizes the session panel's ladder offers (owner's request, 6 December 2026): five
    /// steps from 200K to 1M, like the effort, smallest first.
    public static let ladderSizes = [200_000, 400_000, 600_000, 800_000, 1_000_000]

    /// The steps of the ladder inside `range`. A saved number between steps fills the step at
    /// or under it (`ladderLevel`), so the ladder keeps its five steps.
    public static func ladderSteps(range: ClosedRange<Int>, current: ContextSizeChoice?) -> [Int] {
        ladderSizes.filter { range.contains($0) }
    }

    /// The step of `tokens` on `steps`: the biggest step at or under it, else the first.
    public static func ladderLevel(_ tokens: Int, steps: [Int]) -> Int? {
        guard !steps.isEmpty else { return nil }
        return steps.lastIndex { $0 <= tokens } ?? 0
    }

    /// The step and word of `choice` on the ladder: a number fills its step; Agent default and
    /// Aviary decides fill none and name themselves ("Default", "Auto").
    public static func ladderStep(_ choice: ContextSizeChoice?, steps: [Int])
        -> (level: Int?, word: String)
    {
        switch choice {
        case .tokens(let n): (ladderLevel(n, steps: steps), SessionText.compact(Int64(n)))
        case .aviaryDecides: (nil, "Auto")
        case .agentDefault, nil: (nil, "Default")
        }
    }

    /// The picker id of a choice and back: `default`, `auto` or the number.
    public static func pickerId(_ choice: ContextSizeChoice) -> String {
        switch choice {
        case .agentDefault: "default"
        case .aviaryDecides: "auto"
        case .tokens(let n): String(n)
        }
    }

    public static func choice(pickerId id: String) -> ContextSizeChoice? {
        switch id {
        case "default": .agentDefault
        case "auto": .aviaryDecides
        default: Int(id).map { .tokens($0) }
        }
    }

    public static func title(_ kind: ContextSizeChoice.Kind) -> String {
        switch kind {
        case .agentDefault: agentDefaultTitle
        case .aviaryDecides: aviaryDecidesTitle
        case .number: numberTitle
        }
    }

    /// The choice that `size` (`auto` or digits) and `autoContext` give. A size that is neither
    /// `auto` nor a number reads as the agent's default.
    public static func selection(size: String?, autoContext: String?) -> ContextSizeChoice {
        let size = size ?? ProjectSettingLimits.contextSizeAuto
        if let number = Int(size), size.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return .tokens(number)
        }
        return autoContext == applyLevel ? .aviaryDecides : .agentDefault
    }

    /// The writes, in order, that turn the saved `size` and `autoContext` into `choice`; only
    /// the keys that change. Nil when the choice cannot be saved: a number outside `range`, or
    /// any choice when `range` is nil (the agent takes no size).
    public static func writes(
        for choice: ContextSizeChoice, size: String?, autoContext: String?,
        range: ClosedRange<Int>?
    ) -> [ContextSizeWrite]? {
        guard let range else { return nil }
        let auto = ProjectSettingLimits.contextSizeAuto
        let currentSize = size ?? auto
        var out: [ContextSizeWrite] = []
        func setSize(_ value: String) {
            if currentSize != value { out.append(ContextSizeWrite(.contextSize, value)) }
        }
        func leaveApply() {
            if autoContext == applyLevel {
                out.append(ContextSizeWrite(.autoContext, leaveApplyLevel))
            }
        }
        switch choice {
        case .agentDefault:
            setSize(auto)
            leaveApply()
        case .aviaryDecides:
            setSize(auto)
            if autoContext != applyLevel { out.append(ContextSizeWrite(.autoContext, applyLevel)) }
        case .tokens(let number):
            guard range.contains(number) else { return nil }
            setSize(String(number))
            leaveApply()
        }
        return out
    }
}
