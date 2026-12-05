import AviaryImages
import AviaryKit
import Foundation

// The per-run managed settings of the agent (context plan, stage 3, rulings S1, S2, S3, S10).
//
// The definition's `context.managedSettings` names one drop-in file below `/etc/`. The daemon
// renders it at every start and sends it to a guest of protocol 6 or later as a root-owned
// system file: `allowedMcpServers` and `allowManagedMcpServersOnly` when `run.agent.mcp.allow`
// is set, the hook set's `hooks` when `run.agent.hookSet` names one, and `{}` when nothing is
// set, so a file of an earlier run never stays. A guest of protocol 5 gets no system file and
// no context entry; a hook set refuses the start with it.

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
}
