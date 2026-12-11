import AviaryImages
import AviaryKit
import AviaryWorkspace
import Foundation

// The per-run managed settings of the agent (context plan, stage 3, rulings S1, S2, S3, S10).
//
// The definition's `context.managedSettings` names one drop-in file below `/etc/`. The daemon
// renders it at every start and sends it to a guest of protocol 6 or later as a root-owned
// system file: `allowedMcpServers` and `allowManagedMcpServersOnly` when `run.agent.mcp.allow`
// is set, the hook set's `hooks` when `run.agent.hookSet` names one, and `{}` when nothing is
// set, so a file of an earlier run never stays. A guest of protocol 5 gets no system file and
// no context entry; a hook set refuses the start with it. A guest of protocol 8 or later gets
// the same file with the `report-mode` hook added (amendment C66, tier 2), so every Claude
// Code run reports its permission mode; an older guest has no such command.

/// Renders the drop-in file of a run's managed settings.
public enum ManagedRunSettings {
    /// The mode of the file: root-owned, readable by the agent's user.
    public static let fileMode = "0644"
    /// The most bytes of the rendered file (with its final newline).
    public static let maxBytes = 6 * 1024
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
        path: String?, allow: [String]?, hookSet: Data?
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
                // Spec is silent: the value of `hooks` must be an object, as the agent's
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
        // Foundation's `sortedKeys` order (case-insensitive first), so the bytes are the same
        // for the same input; the guest and the agent read the object, not its order.
        let data: Data
        do {
            data = try JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        } catch {
            throw AviaryError(
                .configInvalid, message: "The run's managed settings could not be written.")
        }
        let bytes = Array(data) + [0x0A]
        guard bytes.count <= maxBytes else {
            throw AviaryError(
                .configInvalid,
                message: "The run's managed settings are \(bytes.count) bytes, more than "
                    + "\(maxBytes). Use a shorter run.agent.mcp.allow or another hook set.")
        }
        return RunSystemFile(path: path, mode: fileMode, data: bytes)
    }

    // MARK: The report-mode hook (amendment C66, tier 2)

    /// The guest's command that reports the agent's permission mode. It always exits 0.
    public static let reportModeCommand = "/usr/local/libexec/aviary-guest hook report-mode"
    /// The most seconds the agent waits for the report.
    public static let reportModeTimeout = 5
    /// The hook events that report: a prompt, each tool use and each turn's end. Spec is
    /// silent: these three, so a live set is answered at the latest when the turn ends.
    public static let reportModeEvents = ["PostToolUse", "Stop", "UserPromptSubmit"]
    /// The run note when the report-mode hook does not fit in `maxBytes`.
    public static let reportModeTooLongNote =
        "The run's managed settings leave no room for the permission mode report, so the panel "
        + "does not show the agent's live mode. Use a shorter run.agent.mcp.allow."

    /// The hook set's object (`hookSet`, nil for none) with one `report-mode` hook added to
    /// each event of `reportModeEvents` that does not run it yet. An event whose value is not
    /// a list is left as it is. Nil when `hookSet` is not an object of the hook set's shape;
    /// `render` refuses such a set anyway.
    public static func addingReportMode(to hookSet: Data?) -> Data? {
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
        for event in reportModeEvents {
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
            if event == "PostToolUse" { group["matcher"] = "*" }
            groups.append(group)
            hooks[event] = groups
        }
        object[hooksKey] = hooks
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// The definition's `context.files` as `configureRun` carries them (ruling S6).
    public static func contextFiles(_ context: AgentDefinition.Context?) -> [RunContextFile] {
        (context?.files ?? []).map {
            RunContextFile(
                id: $0.id, base: $0.base == .home ? .home : .workspace, path: $0.path,
                folder: $0.folder)
        }
    }
}

extension RunAgentLaunch {
    /// The managed settings file of a run start (rulings S2, S3, S10). A hook set must be one
    /// the definition names, and the definition must name the managed settings file, or the
    /// start is refused with `configInvalid` before a run exists. `loadHookSet` reads the hook
    /// set's JSON object from the app's resources.
    public func managedSettingsStart(
        hookSet: String?, allow: [String]?,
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
        return try ManagedRunSettings.render(
            path: context?.managedSettings, allow: allow, hookSet: hookData)
    }

    /// Amendment C66, tier 2: the managed settings file with the `report-mode` hook added,
    /// for a guest of protocol 8 or later, which has the command. Nil, with no note, when the
    /// run has no managed settings to write (an agent with no managed settings file, such as
    /// Codex). Nil with a note, never a refusal, when the hook does not fit in the limit.
    /// Call it after `managedSettingsStart` took the same arguments without a refusal.
    public func managedSettingsWithReport(
        hookSet: String?, allow: [String]?,
        loadHookSet: (String) throws(AviaryError) -> Data
    ) -> (file: RunSystemFile?, note: String?) {
        guard let path = context?.managedSettings else { return (nil, nil) }
        var hookData: Data?
        if let hookSet {
            guard let data = try? loadHookSet(hookSet) else { return (nil, nil) }
            hookData = data
        }
        guard let merged = ManagedRunSettings.addingReportMode(to: hookData) else {
            return (nil, nil)
        }
        do {
            let file = try ManagedRunSettings.render(path: path, allow: allow, hookSet: merged)
            return (file, nil)
        } catch {
            guard error.code == .configInvalid,
                error.message.hasPrefix("The run's managed settings are ")
            else { return (nil, nil) }
            return (nil, ManagedRunSettings.reportModeTooLongNote)
        }
    }
}

/// The read-only copy of a link's notebook that a run of a linked pair gets at start (design
/// C72, task K5). Nothing in the copy ever comes back: no path of it is in a definition's
/// `persist`, and only an approved proposal changes a notebook.
public enum RunMemoryCopy {
    /// Claude Code: the notebook as a root-owned file the agent can read and not write, and one
    /// import line in the managed memory.
    public static let claudeNotebookPath = "/etc/claude-code/aviary-memory.md"
    /// Spec is silent: the managed memory file. Claude Code reads `/etc/claude-code/CLAUDE.md`
    /// on Linux as its managed policy memory; the shipped image holds none, so the line is the
    /// whole file.
    public static let claudeManagedMemoryPath = "/etc/claude-code/CLAUDE.md"
    public static let claudeImportLine = "@" + claudeNotebookPath + "\n"
    /// Codex: a section in `AGENTS.md` in the agent's home, mode 0444. Spec is silent: Codex
    /// has no root-owned memory file, so the copy is a home file without write bits; a change
    /// the agent makes there stays in the VM, as `~/.codex/AGENTS.md` is not kept.
    public static let codexHomePath = ".codex/AGENTS.md"
    public static let codexMode = "0444"

    public static let heading =
        "# Shared memory (Aviary)\n\nA read-only copy of the notebook of this project's memory "
        + "link. A change here is not kept; Aviary offers memory changes for review after the "
        + "run.\n\n"
    static let cutNote = "\n\n(The shared memory is cut here; the rest is left out.)\n"
    static let notOwnImage =
        "This run's image is not Aviary's own base image and may hold its own agent memory; "
        + "the shared memory was not copied, so that memory is not replaced."

    /// The guest takes at most 8 KiB of system files in all (`GuestLimits.systemFilesBytes`,
    /// checked by the guest and by `ConfigureRun`). The Claude Code copy shares that bound with
    /// the managed settings file and the import line, so it gets only what they leave, far less
    /// than the 32 KiB cap of a notebook copy.
    public static let claudeSystemFilesBytes = GuestLimits.systemFilesBytes

    /// The bytes left for the Claude Code copy beside `managed`, the agent guide (amendment
    /// C74) and the import line.
    public static func claudeCopyBytes(managed: RunSystemFile?, guide: String = "") -> Int {
        claudeSystemFilesBytes - (managed?.data.count ?? 0) - guide.utf8.count
            - claudeImportLine.utf8.count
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
    /// files with the copy for Claude Code. `systemFiles` is false for a guest before protocol
    /// 6. `ownImage` is false for a project or custom image: the copy would replace a memory
    /// file the image may hold, so it is left out. Returns the files and one note when the
    /// copy was cut or could not be sent.
    ///
    /// Amendments C74 and C83: `guide` is the agent guide (`AgentGuide.text`) and `guidePath` the
    /// definition's place for it. An absolute path is a root-owned system file (mode 0644), a
    /// `~/` path a home file (mode 0444); it needs Aviary's own image, and a system file also
    /// needs `systemFiles` and room beside the managed settings, else the guide is left out
    /// with no note. At Claude Code's managed memory it opens that file, with or without the
    /// notebook import; at Codex's `AGENTS.md` it opens the home file that holds the notebook.
    /// An agent without `guidePath` gets no guide.
    public static func files(
        agentId: String, notebook: (text: String, cut: Bool)?, managed: RunSystemFile?,
        systemFiles: Bool, ownImage: Bool, guide: String? = nil, guidePath: String? = nil
    ) -> (system: [RunSystemFile], home: [RunHomeFile], note: String?) {
        let placed: (text: String, path: String)? = {
            guard let guide, let guidePath, ownImage else { return nil }
            if guidePath.hasPrefix("/") {
                guard systemFiles, claudeCopyBytes(managed: managed, guide: guide) >= 0 else {
                    return nil
                }
            }
            return (guide, guidePath)
        }()
        let claudeGuide =
            agentId == "claude-code" && placed?.path == claudeManagedMemoryPath
            ? placed?.text : nil
        let codexGuide =
            agentId == "codex" && placed?.path == "~/" + codexHomePath ? placed?.text : nil
        var out = notebookFiles(
            agentId: agentId, notebook: notebook, managed: managed, systemFiles: systemFiles,
            ownImage: ownImage, claudeGuide: claudeGuide, codexGuide: codexGuide)
        if let placed, claudeGuide == nil, codexGuide == nil {
            if placed.path.hasPrefix("/") {
                out.system.append(
                    RunSystemFile(path: placed.path, mode: "0644", data: Array(placed.text.utf8)))
            } else {
                out.home.append(
                    RunHomeFile(
                        path: String(placed.path.dropFirst(2)), mode: codexMode,
                        data: Array(placed.text.utf8)))
            }
        }
        return out
    }

    private static func notebookFiles(
        agentId: String, notebook: (text: String, cut: Bool)?, managed: RunSystemFile?,
        systemFiles: Bool, ownImage: Bool, claudeGuide: String?, codexGuide: String?
    ) -> (system: [RunSystemFile], home: [RunHomeFile], note: String?) {
        let guide = claudeGuide
        guard let notebook, !notebook.text.isEmpty else {
            if let guide {
                return (
                    [
                        RunSystemFile(
                            path: claudeManagedMemoryPath, mode: "0644", data: Array(guide.utf8))
                    ], [], nil
                )
            }
            if let codexGuide {
                return (
                    [],
                    [
                        RunHomeFile(
                            path: codexHomePath, mode: codexMode, data: Array(codexGuide.utf8))
                    ],
                    nil
                )
            }
            return ([], [], nil)
        }
        let body = heading + notebook.text + "\n"
        let longer = "The shared memory was longer than the run can take; it was cut."
        switch agentId {
        case "claude-code", "codex":
            guard ownImage else { return ([], [], notOwnImage) }
        default:
            break
        }
        switch agentId {
        case "claude-code":
            guard systemFiles else {
                return (
                    [], [],
                    "This run's image is older than shared memory; the notebook was not copied."
                )
            }
            // A root-owned file is the only way the agent cannot change it.
            let room = claudeCopyBytes(managed: managed, guide: guide ?? "")
            guard room > cutNote.utf8.count + heading.utf8.count else {
                return (
                    guide.map {
                        [
                            RunSystemFile(
                                path: claudeManagedMemoryPath, mode: "0644",
                                data: Array($0.utf8))
                        ]
                    } ?? [], [],
                    "The shared memory did not fit beside the managed settings; it was not copied."
                )
            }
            let copy = capped(body, maxBytes: room)
            return (
                [
                    RunSystemFile(
                        path: claudeNotebookPath, mode: "0644", data: Array(copy.text.utf8)),
                    RunSystemFile(
                        path: claudeManagedMemoryPath, mode: "0644",
                        data: Array(((guide ?? "") + claudeImportLine).utf8)),
                ], [],
                copy.cut || notebook.cut ? longer : nil
            )
        case "codex":
            let copy = capped(
                codexGuide.map { $0 + "\n" + body } ?? body,
                maxBytes: MemoryLimits.maxNotebookCopyBytes)
            return (
                [],
                [RunHomeFile(path: codexHomePath, mode: codexMode, data: Array(copy.text.utf8))],
                copy.cut || notebook.cut ? longer : nil
            )
        default:
            // Spec is silent: an agent other than Claude Code and Codex has no known memory file.
            return (
                [], [], "This agent has no place for shared memory; the notebook was not copied."
            )
        }
    }
}
