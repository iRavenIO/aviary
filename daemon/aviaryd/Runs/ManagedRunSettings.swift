import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryWorkspace
import Foundation

// The per-run managed settings of the agent.
//
// The definition's `context.managedSettings` names one drop-in file below `/etc/`. The daemon
// renders it at every start and sends it to a guest of protocol 6 or later as a root-owned
// system file: `allowedMcpServers` and `allowManagedMcpServersOnly` when `run.agent.mcp.allow`
// is set, the hook set's `hooks` when `run.agent.hookSet` names one, and `{}` when nothing is
// set, so a file of an earlier run never stays. A guest of protocol 5 gets no system file and
// no context entry; a hook set refuses the start with it. A guest of protocol 8 or later gets
// the same file with the `report-mode` hook added, so every run with such a
// file reports its permission mode; an older guest has no such command.
//
// For an agent whose definition says `context.sift: post`, `run.context.sift`
// decides the one output hook. Not set: the hook set as written (its `cap-output` hook means
// cap). `off`: neither. `cap` or `smart`: a guest of protocol 15 or newer gets one
// `hook sift --level` in place of `cap-output`; an older guest keeps the hook set as written.

/// Renders the drop-in file of a run's managed settings.
public enum ManagedRunSettings {
    /// The mode of the file: root-owned, readable by the agent's user.
    public static let fileMode = "0644"
    /// The most bytes of the rendered file (with its final newline).
    public static let maxBytes = 6 * 1024
    /// The agent's auto mode is always off. Aviary offers no such mode, its controls count the agent's modes without it, and the
    /// gateway refuses the calls the agent makes in it.
    static let noAutoMode = ["disableAutoMode": "disable"]
    /// The only top-level key a hook set's object may hold.
    public static let hooksKey = "hooks"

    /// The words for a guest older than the system files, when the run has a hook set.
    public static let noHookSetMessage =
        "This run's image is older than hook sets (run.agent.hookSet). Start the run again to "
        + "rebuild it, or set run.agent.hookSet to none."

    /// The file for `path` (the definition's `managedSettings`), the run's MCP allowlist
    /// (`allow`, nil when not set; an empty list is a set list) and the hook set's JSON object
    /// (`hookSet`, nil when no set is on). Nil when `path` is nil and no hook set is on.
    ///
    /// The data is one JSON object with sorted keys and a final newline. A server name is only
    /// ever a JSON string value; the hook set's object may hold only the key `hooks`, whose
    /// value is an object. A result over `maxBytes` is refused with `configInvalid`.
    public static func render(
        path: String?, allow: [String]?, hookSet: Data?, pins: PolicyPins = .none
    ) throws(AviaryError) -> RunSystemFile? {
        guard let path else {
            guard hookSet == nil else {
                throw AviaryError(
                    .configInvalid,
                    message: "The agent's definition names no managed settings file, so a hook "
                        + "set cannot be used. Set run.agent.hookSet to none.")
            }
            return nil
        }
        var object: [String: Any] = [:]
        if let hookSet {
            guard let parsed = (try? JSONSerialization.jsonObject(with: hookSet)) as? [String: Any]
            else {
                throw AviaryError(.configInvalid, message: "The hook set is not a JSON object.")
            }
            for (key, value) in parsed {
                guard key == hooksKey else {
                    throw AviaryError(
                        .configInvalid,
                        message: "The hook set holds a key other than \"hooks\", so it is not "
                            + "used.")
                }
                // The value of `hooks` must be an object, as the agent's
                // settings take it; any other shape is refused rather than passed on.
                guard value is [String: Any] else {
                    throw AviaryError(
                        .configInvalid, message: "The hook set's \"hooks\" is not an object.")
                }
                object[key] = value
            }
        }
        if let allow {
            object["allowedMcpServers"] = allow.map { ["serverName": $0] }
            object["allowManagedMcpServersOnly"] = true
        }
        object["permissions"] = noAutoMode
        pins.write(into: &object)
        guard let bytes = AgentFileFormat.sortedJSON(object) else {
            throw AviaryError(
                .configInvalid, message: "The run's managed settings could not be written.")
        }
        guard bytes.count <= maxBytes else {
            throw AviaryError(
                .configInvalid,
                message: "The run's managed settings are \(bytes.count) bytes, more than "
                    + "\(maxBytes). Use a shorter run.agent.mcp.allow or another hook set.")
        }
        return RunSystemFile(path: path, mode: fileMode, data: bytes)
    }

    // MARK: Sift

    /// The hook of the hook set `aviary-context`, which means level `cap`.
    static let capOutputCommand = "/usr/local/libexec/aviary-guest hook cap-output"
    /// The hooks of the hook set `aviary-context` that only a guest of
    /// `GuestProtocol.firstLargeSystemFilesProtocol` or later has (lean context).
    static let leanHookCommands: Set<String> = [
        "/usr/local/libexec/aviary-guest hook cap-effort",
        "/usr/local/libexec/aviary-guest hook read-gate",
    ]
    /// The start of the Sift hook's command; only one of `cap` and `smart` follows it.
    static let siftCommandPrefix = "/usr/local/libexec/aviary-guest hook sift --level "
    /// The seconds the agent gives the hook.
    public static let siftTimeout = 10
    /// The run note for a guest without `hook sift`.
    public static let noSiftNote =
        "This run's image is older than output sifting (run.context.sift), so no sifting hook "
        + "was added. Rebuild the base image."
    /// The run note when the Sift hook does not fit in `maxBytes`.
    public static let siftTooLongNote =
        "The run's managed settings leave no room for the output sifting hook, so it was not "
        + "added. Use a shorter run.agent.mcp.allow."

    /// The hook set's object (`hookSet`, nil for none) with its output hooks replaced by what
    /// `level` asks for: `cap-output` and `sift` are taken out of `PostToolUse`, and for `cap`
    /// or `smart` one Sift hook is added. When `cap-output` was there, `cap` and `smart` keep it
    /// for the `Agent` tool only, which Sift leaves alone, so a subagent's long report is still
    /// saved to a file. A nil level changes nothing. A set of another shape
    /// is returned as it is, so `render` refuses it. `names` are the agent's names of the moments
    /// and the tools; the doc comments here use the ones of the first agent.
    public static func applyingSift(
        _ level: ConfigRun.Context.Sift?, to hookSet: Data?, names: AgentDefinition.Hooks?
    ) -> Data? {
        guard let level, let afterTool = names?.afterTool else { return hookSet }
        if level == .off, hookSet == nil { return nil }
        var object: [String: Any] = [:]
        if let hookSet {
            guard let parsed = (try? JSONSerialization.jsonObject(with: hookSet)) as? [String: Any]
            else { return hookSet }
            object = parsed
        }
        guard var hooks = (object[hooksKey] ?? [String: Any]()) as? [String: Any],
            var groups = (hooks[afterTool] ?? [Any]()) as? [Any]
        else { return hookSet }
        var hadCapOutput = false
        groups = groups.compactMap { group -> Any? in
            guard var fields = group as? [String: Any], let entries = fields["hooks"] as? [Any]
            else { return group }
            let kept = entries.filter { entry in
                guard let command = (entry as? [String: Any])?["command"] as? String else {
                    return true
                }
                if command == capOutputCommand { hadCapOutput = true }
                return command != capOutputCommand && !command.hasPrefix(siftCommandPrefix)
            }
            if kept.count == entries.count { return group }
            if kept.isEmpty { return nil }
            fields["hooks"] = kept
            return fields
        }
        if level != .off {
            let entry: [String: Any] = [
                "type": "command", "command": siftCommandPrefix + level.rawValue,
                "timeout": siftTimeout,
            ]
            let group: [String: Any] = ["matcher": "*", "hooks": [entry]]
            groups.append(group)
            if hadCapOutput, let subagent = names?.subagentTool {
                let report: [String: Any] = [
                    "type": "command", "command": capOutputCommand, "timeout": siftTimeout,
                ]
                groups.append(["matcher": subagent, "hooks": [report]] as [String: Any])
            }
        }
        hooks[afterTool] = groups.isEmpty ? nil : groups
        object[hooksKey] = hooks.isEmpty ? nil : hooks
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? hookSet
    }

    /// `file` for a guest of `guestProtocol`: a guest older than
    /// `GuestProtocol.firstLargeSystemFilesProtocol` has no `cap-effort` and no `read-gate`
    /// command, and a `PreToolUse` hook that exits 2 blocks the tool, so both are taken out.
    /// A file that holds neither is returned as it is.
    public static func forGuest(
        _ file: RunSystemFile?, guestProtocol: Int, names: AgentDefinition.Hooks?
    ) -> RunSystemFile? {
        guard let file, let beforeTool = names?.beforeTool,
            guestProtocol < GuestProtocol.firstLargeSystemFilesProtocol,
            var object = (try? JSONSerialization.jsonObject(with: Data(file.data)))
                as? [String: Any],
            var hooks = object[hooksKey] as? [String: Any],
            let groups = hooks[beforeTool] as? [Any]
        else { return file }
        var removed = false
        let kept = groups.compactMap { group -> Any? in
            guard var fields = group as? [String: Any], let entries = fields["hooks"] as? [Any]
            else { return group }
            let left = entries.filter { entry in
                guard let command = (entry as? [String: Any])?["command"] as? String,
                    leanHookCommands.contains(command)
                else { return true }
                removed = true
                return false
            }
            if left.count == entries.count { return group }
            if left.isEmpty { return nil }
            fields["hooks"] = left
            return fields
        }
        guard removed else { return file }
        hooks[beforeTool] = kept.isEmpty ? nil : kept
        object[hooksKey] = hooks.isEmpty ? nil : hooks
        guard let data = AgentFileFormat.sortedJSON(object) else { return nil }
        return RunSystemFile(path: file.path, mode: file.mode, data: data)
    }

    // MARK: The policy's pins

    /// The values the run's policy governs, written into the managed file so that no project
    /// or user settings file of the agent, and no change the agent makes during the run, can
    /// get around them. Managed settings rank above both. Empty with no policy, so the file is
    /// then the same, byte for byte, as without pins.
    public struct PolicyPins: Codable, Sendable, Equatable {
        /// `permissions.disableBypassPermissionsMode: "disable"`: the bypass mode cannot be
        /// turned on.
        public var disableBypass: Bool
        /// `model`: the run's resolved model.
        public var model: String?
        /// `availableModels`: the models the person or the agent may switch to.
        public var availableModels: [String]?

        public init(
            disableBypass: Bool = false, model: String? = nil, availableModels: [String]? = nil
        ) {
            self.disableBypass = disableBypass
            self.model = model
            self.availableModels = availableModels
        }

        /// No pins.
        public static let none = PolicyPins()

        /// The pins of a run with `config` (after the policy fills) for an agent offering
        /// `models`. Bypass is pinned off when the policy forces `run.agent.skipPermissions`
        /// to false or allows no `true`, and the run does not skip permissions. The model is
        /// pinned when the policy forces or limits `run.agent.model` and the run has a model;
        /// the available models are then the forced one, or the agent's models the policy
        /// allows, with the run's own model always among them.
        public static func make(config: FrozenRunConfig, models: [String]) -> PolicyPins {
            guard let policy = config.policy?.document else { return .none }
            var pins = PolicyPins()
            let mark = SourceMark(file: "", line: 0, column: 0)
            let skipPath = KeyPath(keys: "run", "agent", "skipPermissions")
            let forcedSkip = policy.force.node(at: skipPath)?.bool
            let skipRule = policy.allowRule(for: skipPath)
            let bypassBarred =
                forcedSkip == false
                || (skipRule.map { !$0.allows(ConfigNode(.bool(true), mark: mark)) } ?? false)
            pins.disableBypass = bypassBarred && !config.skipPermissions
            let forcedModel = policy.force.node(at: PolicyDocument.modelPath)?.string
            let modelRule = policy.allowRule(for: PolicyDocument.modelPath)
            if let model = config.agentModel, forcedModel != nil || modelRule != nil {
                pins.model = model
                var list =
                    forcedModel != nil
                    ? [model] : PolicyDocument.offeredModels(models, under: policy)
                if !list.contains(model) { list.append(model) }
                pins.availableModels = list
            }
            return pins
        }

        func write(into object: inout [String: Any]) {
            if disableBypass {
                object["permissions"] = noAutoMode.merging(
                    ["disableBypassPermissionsMode": "disable"]) { $1 }
            }
            if let model { object["model"] = model }
            if let availableModels { object["availableModels"] = availableModels }
        }
    }

    /// A guest too old for system files would ignore what the policy forces or limits, and the
    /// agent's own settings could then get around it.
    public static let noPinsMessage =
        "The policy governs a setting of the agent that this run's image is too old to hold. "
        + "Start the run again to rebuild it. A run with a pinned image version or a golden image "
        + "needs another image."
    /// The same for an agent whose definition has no managed settings file, whatever the image.
    public static let noBypassPinNote =
        "The policy does not allow Allow all. This run starts asking for permission, but this agent "
        + "has no settings file that Aviary can lock, so its own settings can still turn asking off."

    // MARK: The report-mode hook

    /// The guest's command that reports the agent's permission mode. It always exits 0.
    public static let reportModeCommand = "/usr/local/libexec/aviary-guest hook report-mode"
    /// The most seconds the agent waits for the report.
    public static let reportModeTimeout = 5
    /// The run note when the report-mode hook does not fit in `maxBytes`.
    public static let reportModeTooLongNote =
        "The run's managed settings leave no room for the permission mode report, so the panel "
        + "does not show the agent's live mode. Use a shorter run.agent.mcp.allow."

    /// The hook set's object (`hookSet`, nil for none) with one `report-mode` hook added to
    /// each moment that does not run it yet: a prompt, each tool use and each turn's end. These three, so a live set is answered at the latest when the turn ends. A moment
    /// whose value is not a list is left as it is. Nil when `hookSet` is not an object of the hook set's shape;
    /// `render` refuses such a set anyway.
    public static func addingReportMode(
        to hookSet: Data?, names: AgentDefinition.Hooks?
    ) -> Data? {
        var object: [String: Any] = [:]
        if let hookSet {
            guard let parsed = (try? JSONSerialization.jsonObject(with: hookSet)) as? [String: Any]
            else { return nil }
            object = parsed
        }
        guard var hooks = (object[hooksKey] ?? [String: Any]()) as? [String: Any] else {
            return nil
        }
        let entry: [String: Any] = [
            "type": "command", "command": reportModeCommand, "timeout": reportModeTimeout,
        ]
        for event in [names?.afterTool, names?.turnEnd, names?.prompt].compactMap({ $0 }) {
            guard var groups = (hooks[event] ?? [Any]()) as? [Any] else { continue }
            let present = groups.contains { group in
                guard let group = group as? [String: Any],
                    let entries = group["hooks"] as? [Any]
                else { return false }
                return entries.contains {
                    ($0 as? [String: Any])?["command"] as? String == reportModeCommand
                }
            }
            if present { continue }
            var group: [String: Any] = ["hooks": [entry]]
            if event == names?.afterTool { group["matcher"] = "*" }
            groups.append(group)
            hooks[event] = groups
        }
        object[hooksKey] = hooks
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// The definition's `context.files` as `configureRun` carries them.
    public static func contextFiles(_ context: AgentDefinition.Context?) -> [RunContextFile] {
        (context?.files ?? []).map {
            RunContextFile(
                id: $0.id, base: $0.base == .home ? .home : .workspace, path: $0.path,
                folder: $0.folder)
        }
    }
}

extension RunAgentLaunch {
    /// The managed settings file of a run start. A hook set must be one
    /// the definition names, and the definition must name the managed settings file, or the
    /// start is refused with `configInvalid` before a run exists. `loadHookSet` reads the hook
    /// set's JSON object from the app's resources.
    public func managedSettingsStart(
        hookSet: String?, allow: [String]?, pins: ManagedRunSettings.PolicyPins = .none,
        sift: ConfigRun.Context.Sift? = nil,
        loadHookSet: (String) throws(AviaryError) -> Data
    ) throws(AviaryError) -> RunSystemFile? {
        var hookData: Data?
        if let hookSet {
            guard let context, context.hookSets.contains(hookSet) else {
                throw AviaryError(
                    .configInvalid,
                    message: "\(displayName) has no hook set \(hookSet). Set run.agent.hookSet "
                        + "to none or to a set the agent names.")
            }
            guard context.managedSettings != nil else {
                throw AviaryError(
                    .configInvalid,
                    message: "\(displayName) names no managed settings file, so a hook set "
                        + "cannot be used. Set run.agent.hookSet to none.")
            }
            hookData = try loadHookSet(hookSet)
        }
        // Here only `off` changes the set: the `sift` hook waits for the guest's protocol.
        if siftLevel(sift) == .off {
            hookData = ManagedRunSettings.applyingSift(
                .off, to: hookData, names: hooks)
        }
        return try ManagedRunSettings.render(
            path: context?.managedSettings, allow: allow, hookSet: hookData, pins: pins)
    }

    /// `sift` when the agent takes it through this file: its definition says
    /// `context.sift: post` and names a managed settings file. Nil otherwise.
    public func siftLevel(_ sift: ConfigRun.Context.Sift?) -> ConfigRun.Context.Sift? {
        guard context?.sift == .post, context?.managedSettings != nil else { return nil }
        return sift
    }

    /// The managed settings file with the Sift hook (and `report-mode`), for a guest of
    /// protocol 15 or newer. Nil, with no note, when the level is not `cap` or `smart` for
    /// this agent. Nil with a note when the hook does not fit in the limit. Call it after
    /// `managedSettingsStart` took the same arguments without a refusal.
    public func managedSettingsWithSift(
        hookSet: String?, allow: [String]?, pins: ManagedRunSettings.PolicyPins = .none,
        sift: ConfigRun.Context.Sift?,
        loadHookSet: (String) throws(AviaryError) -> Data
    ) -> (file: RunSystemFile?, note: String?) {
        guard let path = context?.managedSettings, let level = siftLevel(sift), level != .off
        else { return (nil, nil) }
        do {
            var hookData: Data?
            if let hookSet { hookData = try loadHookSet(hookSet) }
            let data = ManagedRunSettings.applyingSift(level, to: hookData, names: hooks)
            if let report = ManagedRunSettings.addingReportMode(
                to: data, names: hooks),
                let file = try? ManagedRunSettings.render(
                    path: path, allow: allow, hookSet: report, pins: pins)
            {
                return (file, nil)
            }
            // Without `report-mode`: the report's own note says why.
            return (
                try ManagedRunSettings.render(path: path, allow: allow, hookSet: data, pins: pins),
                nil
            )
        } catch {
            return (nil, ManagedRunSettings.siftTooLongNote)
        }
    }

    /// The managed settings file with the `report-mode` hook added,
    /// for a guest of protocol 8 or later, which has the command. Nil, with no note, when the
    /// run has no managed settings to write (an agent with no managed settings
    /// file). Nil with a note, never a refusal, when the hook does not fit in the limit.
    /// Call it after `managedSettingsStart` took the same arguments without a refusal.
    public func managedSettingsWithReport(
        hookSet: String?, allow: [String]?, pins: ManagedRunSettings.PolicyPins = .none,
        sift: ConfigRun.Context.Sift? = nil,
        loadHookSet: (String) throws(AviaryError) -> Data
    ) -> (file: RunSystemFile?, note: String?) {
        guard let path = context?.managedSettings else { return (nil, nil) }
        var hookData: Data?
        if let hookSet {
            guard let data = try? loadHookSet(hookSet) else { return (nil, nil) }
            hookData = data
        }
        if siftLevel(sift) == .off {
            hookData = ManagedRunSettings.applyingSift(
                .off, to: hookData, names: hooks)
        }
        guard
            let merged = ManagedRunSettings.addingReportMode(
                to: hookData, names: hooks)
        else {
            return (nil, nil)
        }
        do {
            let file = try ManagedRunSettings.render(
                path: path, allow: allow, hookSet: merged, pins: pins)
            return (file, nil)
        } catch {
            guard error.code == .configInvalid,
                error.message.hasPrefix("The run's managed settings are ")
            else { return (nil, nil) }
            return (nil, ManagedRunSettings.reportModeTooLongNote)
        }
    }
}

/// Sift for an agent of `context.sift: wrap`: the agent's own hooks file with the
/// hook that rewrites a command before it runs. Every run VM
/// boots from a fresh clone, so no file of an earlier run stays.
public enum WrapSiftSettings {
    /// The file for an agent with the names `names`; nil when it has no file, moment or shell tool
    /// for the hook. The names hold no character JSON escapes (the definition's schema).
    static func file(_ names: AgentDefinition.Hooks?) -> RunSystemFile? {
        guard let path = names?.file, let moment = names?.beforeTool, let tool = names?.shellTool
        else { return nil }
        let text =
            #"{"hooks":{"\#(moment)":[{"matcher":"\#(tool)","hooks":[{"type":"command","#
            + #""command":"/usr/local/libexec/aviary-guest hook sift-rewrite","timeout":10}]}]}}"#
            + "\n"
        return RunSystemFile(
            path: path, mode: ManagedRunSettings.fileMode, data: Array(text.utf8))
    }

    private static func off(_ agent: String) -> String { "Output sifting is off for \(agent): " }
    public static func capNote(_ agent: String) -> String {
        off(agent) + "\(agent) supports the level smart only."
    }
    public static func asksNote(_ agent: String) -> String {
        off(agent) + "this run asks before it runs commands."
    }
    public static func oldImageNote(_ agent: String) -> String {
        off(agent) + "this run's image is older than output sifting, so rebuild the base image."
    }
    public static func otherImageNote(_ agent: String, path: String) -> String {
        off(agent) + "this run's image is not Aviary's base image and may hold its own " + path
            + "."
    }
}

extension RunAgentLaunch {
    /// The hooks file of a `wrap` agent, or the run note that says why there is none. Both nil
    /// for another agent and for the levels `off` and not set. A rewrite carries an approval,
    /// so the file is written only for a run that skips permissions at its start; the hook
    /// checks `permission_mode` again on every call. An image that is not Aviary's own may
    /// hold its own hooks file, which the host cannot see and the guest would replace.
    public func wrapSift(
        _ level: ConfigRun.Context.Sift?, skipPermissions: Bool, guestProtocol: Int,
        ownImage: Bool
    ) -> (file: RunSystemFile?, note: String?) {
        guard context?.sift == .wrap, let level, level != .off,
            let file = WrapSiftSettings.file(hooks)
        else { return (nil, nil) }
        if level != .smart { return (nil, WrapSiftSettings.capNote(displayName)) }
        if !skipPermissions { return (nil, WrapSiftSettings.asksNote(displayName)) }
        if guestProtocol < GuestProtocol.firstSiftProtocol {
            return (nil, WrapSiftSettings.oldImageNote(displayName))
        }
        if !ownImage {
            return (nil, WrapSiftSettings.otherImageNote(displayName, path: file.path))
        }
        return (file, nil)
    }
}

/// The read-only copy of a link's notebook that a run of a linked pair gets at start (design
/// The definition's `files.notebook` says where it goes: a root-owned file the agent
/// can read and not write, with one import line in the managed memory, or a section of a file in
/// the agent's home, mode 0444. Nothing in the copy ever comes back: no path of it is in a
/// definition's `persist`, and only an approved proposal changes a notebook.
public enum RunMemoryCopy {
    /// The mode of the guide or the copy in the agent's home. The file has no write bits; a change
    /// the agent makes there stays in the VM, as the file is not kept.
    static let homeMode = "0444"
    static let systemMode = "0644"

    public static let heading =
        "# Shared memory (Aviary)\n\nA read-only copy of the notebook of this project's memory "
        + "link. A change here is not kept; Aviary offers memory changes for review after the "
        + "run.\n\n"
    static let cutNote = "\n\n(The shared memory is cut here; the rest is left out.)\n"
    static let notOwnImage =
        "This run's image is not Aviary's own base image and may hold its own agent memory; "
        + "the shared memory was not copied, so that memory is not replaced."

    /// The bound of all system files for a guest of `guestProtocol`: 8 KiB up to protocol 15,
    /// 32 KiB from protocol 16 (lean context). A copy that is a system file shares it
    /// with the managed settings file and the import line, so it gets only what they leave.
    public static func systemFilesBytes(forProtocol guestProtocol: Int) -> Int {
        GuestLimits.systemFilesBytes(forProtocol: guestProtocol)
    }

    /// The bytes left for the copy beside `managed`, the agent guide and the
    /// import line.
    public static func copyBytes(
        managed: RunSystemFile?, guide: String = "", importLine: String,
        guestProtocol: Int = GuestProtocol.firstSystemFilesProtocol
    ) -> Int {
        systemFilesBytes(forProtocol: guestProtocol) - (managed?.data.count ?? 0)
            - guide.utf8.count - importLine.utf8.count
    }

    /// True when `image` is Aviary's own base image. A project image (its steps run as root)
    /// and a custom image may hold their own managed memory, which the host cannot see.
    public static func isOwnImage(_ image: AnyImageID?) -> Bool {
        if case .base? = image { return true }
        return false
    }

    /// `text` within `maxBytes`, cut at the end of a line when it is longer, with the cut note.
    static func capped(_ text: String, maxBytes: Int) -> (text: String, cut: Bool) {
        let room = maxBytes - cutNote.utf8.count
        let cut = MemoryText.prefix(text, maxBytes: room)
        guard cut.cut else { return (text, false) }
        var kept = cut.text
        if let end = kept.lastIndex(of: "\n") {
            kept = String(kept[...end])
        }
        return (kept + cutNote, true)
    }

    /// The files of the copy. `notebook` is the notebook text, already capped at
    /// `MemoryLimits.maxNotebookCopyBytes`; nil means no link, and then there is no file.
    /// `managed` is the run's managed settings file, which shares the guest's bound of system
    /// files with a copy that is one. `systemFiles` is false for a guest before protocol
    /// 6. `ownImage` is false for a project or custom image: the copy would replace a memory
    /// file the image may hold, so it is left out. Returns the files and one note when the
    /// copy was cut or could not be sent.
    ///
    /// `guide` is the agent guide (`AgentGuide.text`) and `guidePath` the
    /// definition's place for it. An absolute path is a root-owned system file (mode 0644), a
    /// `~/` path a home file (mode 0444); it needs Aviary's own image, and a system file also
    /// needs `systemFiles` and room beside the managed settings, else the guide is left out
    /// with no note. Where the copy or its import line goes into the same file, the guide opens
    /// that file. An agent without `guidePath` gets no guide.
    public static func files(
        places: AgentDefinition.Files, notebook: (text: String, cut: Bool)?,
        managed: RunSystemFile?, systemFiles: Bool, ownImage: Bool, guide: String? = nil,
        guidePath: String? = nil, guestProtocol: Int = GuestProtocol.firstSystemFilesProtocol,
        subagents: [RunSystemFile] = []
    ) -> (system: [RunSystemFile], home: [RunHomeFile], note: String?, subagentsSent: Bool) {
        let placed: (text: String, path: String)? = {
            guard let guide, let guidePath, ownImage else { return nil }
            if guidePath.hasPrefix("/") {
                guard systemFiles,
                    copyBytes(
                        managed: managed, guide: guide,
                        importLine: places.notebook?.importText ?? "",
                        guestProtocol: guestProtocol) >= 0
                else {
                    return nil
                }
            }
            return (guide, guidePath)
        }()
        // The file of the copy or of its import line is the guide's: the guide opens it.
        let shared = places.notebook.map { placed?.path == $0.importIn ?? $0.path } ?? false
        let copy = notebookFiles(
            place: places.notebook, notebook: notebook, managed: managed,
            systemFiles: systemFiles, ownImage: ownImage, guide: shared ? placed?.text : nil,
            guestProtocol: guestProtocol)
        var out = (system: copy.system, home: copy.home)
        if let placed, !(shared && copy.isSent) {
            if placed.path.hasPrefix("/") {
                out.system.append(
                    RunSystemFile(
                        path: placed.path, mode: systemMode, data: Array(placed.text.utf8)))
            } else {
                out.home.append(
                    RunHomeFile(
                        path: String(placed.path.dropFirst(2)), mode: homeMode,
                        data: Array(placed.text.utf8)))
            }
        }
        // The subagent definitions come after the settings
        // file, the guide and the notebook copy, and only as a group that fits in what is left,
        // by entries and by bytes.
        if places.subagents != nil, ownImage, systemFiles, !subagents.isEmpty,
            guestProtocol >= GuestProtocol.firstLargeSystemFilesProtocol
        {
            let entries = (managed == nil ? 0 : 1) + out.system.count + subagents.count
            let bytes =
                (managed?.data.count ?? 0) + out.system.reduce(0) { $0 + $1.data.count }
                + subagents.reduce(0) { $0 + $1.data.count }
            if entries <= GuestLimits.systemFiles(forProtocol: guestProtocol),
                bytes <= systemFilesBytes(forProtocol: guestProtocol)
            {
                return (out.system + subagents, out.home, copy.note, true)
            }
        }
        return (out.system, out.home, copy.note, false)
    }

    /// The files of a run, with the guide and the subagent group decided together. `guide`
    /// makes the guide with or without its "How to work" section. The guide with the section
    /// is tried first, with the group; when the group does not fit, the guide is made again
    /// without the section and without the group, which is shorter and so always fits. The
    /// guide names the subagents only when their files were sent.
    public static func filesDecidingSubagents(
        places: AgentDefinition.Files, notebook: (text: String, cut: Bool)?,
        managed: RunSystemFile?, systemFiles: Bool, ownImage: Bool, guidePath: String?,
        guestProtocol: Int, subagents: [RunSystemFile], enabled: Bool = true,
        guide: (_ withSubagents: Bool) -> String?
    ) -> (system: [RunSystemFile], home: [RunHomeFile], note: String?, subagentsSent: Bool) {
        let eligible =
            enabled && places.subagents != nil && ownImage && systemFiles && !subagents.isEmpty
            && guidePath != nil && guestProtocol >= GuestProtocol.firstLargeSystemFilesProtocol
        if eligible {
            let first = files(
                places: places, notebook: notebook, managed: managed, systemFiles: systemFiles,
                ownImage: ownImage, guide: guide(true), guidePath: guidePath,
                guestProtocol: guestProtocol, subagents: subagents)
            if first.subagentsSent { return first }
        }
        return files(
            places: places, notebook: notebook, managed: managed, systemFiles: systemFiles,
            ownImage: ownImage, guide: guide(false), guidePath: guidePath,
            guestProtocol: guestProtocol)
    }

    /// The copy alone, with `guide` before it in the file they share. `isSent` is false when there
    /// is no copy; the guide then goes to its place by itself.
    private static func notebookFiles(
        place: AgentDefinition.Files.Notebook?, notebook: (text: String, cut: Bool)?,
        managed: RunSystemFile?, systemFiles: Bool, ownImage: Bool, guide: String?,
        guestProtocol: Int
    ) -> (system: [RunSystemFile], home: [RunHomeFile], note: String?, isSent: Bool) {
        guard let notebook, !notebook.text.isEmpty else { return ([], [], nil, false) }
        guard let place else {
            return (
                [], [], "This agent has no place for shared memory; the notebook was not copied.",
                false
            )
        }
        guard ownImage else { return ([], [], notOwnImage, false) }
        let body = heading + notebook.text + "\n"
        let longer = "The shared memory was longer than the run can take; it was cut."
        guard let importIn = place.importIn else {
            let copy = capped(
                guide.map { $0 + "\n" + body } ?? body,
                maxBytes: MemoryLimits.maxNotebookCopyBytes)
            let file = RunHomeFile(
                path: String(place.path.dropFirst(2)), mode: homeMode, data: Array(copy.text.utf8))
            return ([], [file], copy.cut || notebook.cut ? longer : nil, true)
        }
        guard systemFiles else {
            return (
                [], [],
                "This run's image is older than shared memory; the notebook was not "
                    + "copied.",
                false
            )
        }
        // A root-owned file is the only way the agent cannot change it.
        let room = copyBytes(
            managed: managed, guide: guide ?? "", importLine: place.importText,
            guestProtocol: guestProtocol)
        guard room > cutNote.utf8.count + heading.utf8.count else {
            return (
                [], [],
                "The shared memory did not fit beside the managed settings; it was not copied.",
                false
            )
        }
        let copy = capped(body, maxBytes: room)
        return (
            [
                RunSystemFile(path: place.path, mode: systemMode, data: Array(copy.text.utf8)),
                RunSystemFile(
                    path: importIn, mode: systemMode,
                    data: Array(((guide ?? "") + place.importText).utf8)),
            ], [], copy.cut || notebook.cut ? longer : nil, true
        )
    }
}
