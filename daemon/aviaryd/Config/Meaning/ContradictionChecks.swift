import AviaryKit
import Foundation

/// A key written beside a value that makes it meaningless in the same file (spec 13.7):
/// `run.changes.apply` beside `run.filesystem.mode: direct`, and `run.network.quic` beside
/// `run.network.mode: allowlist`. Each error is placed at the
/// meaningless key and names the line of the value that makes it so.
///
/// The deciding value is the one the file itself sets for the block, read as the fold of
/// spec 13.3 would: an explicit mode key wins over the block's profile, and an
/// `agents.<id>.run` block of a Project file that sets neither takes the file's `run` block
/// (level 4 under level 5). Values from other files or the built-in defaults are not "in the
/// same file" and never trigger these errors here.
enum ContradictionChecks {
    /// The two dimensions a meaningless key depends on, with the key that sets each and the
    /// value of each profile of spec 7.3 (read from `SecurityProfile`).
    enum Dimension {
        case filesystem
        case network

        var modeKey: [String] {
            switch self {
            case .filesystem: return ["filesystem", "mode"]
            case .network: return ["network", "mode"]
            }
        }

        /// The value each profile sets, read from the table of spec 7.3 in `SecurityProfile`.
        func value(ofProfile profile: String) -> String? {
            guard let known = SecurityProfile(rawValue: profile) else { return nil }
            let row = known.dimensions
            switch self {
            case .filesystem: return row.filesystemMode.rawValue
            case .network: return row.networkMode.rawValue
            }
        }
    }

    /// The key that decides a dimension for a block, and the value it gives.
    struct Decider {
        /// Full key path of the deciding key, such as `run.filesystem.mode` or `run.profile`.
        let path: KeyPath
        /// Where its value is written.
        let mark: SourceMark
        /// The value as written (the mode, or the profile name).
        let written: String
        /// The mode it gives.
        let mode: String
        /// True when a profile decides, not the mode key.
        let byProfile: Bool
    }

    static func check(_ file: MeaningFile) -> [Diagnostic] {
        var out: [Diagnostic] = []
        for block in file.runBlocks {
            if let decider = decider(.filesystem, for: block, in: file), decider.mode == "direct" {
                out += meaningless(
                    ["changes", "apply"], in: block, decider: decider,
                    hint: { removed in
                        decider.byProfile
                            ? "remove \(removed), or use profile strict or open-network"
                            : "remove \(removed), or use filesystem mode isolated"
                    }, removedPath: block.path.appending(key: "changes"))
            }
            // Amendment C65: mode blocked is the allowlist cut down to the agent's own rules,
            // so what has no effect in allowlist mode has none there either.
            if let decider = decider(.network, for: block, in: file),
                decider.mode == "allowlist" || decider.mode == "blocked"
            {
                // tlsPassthrough applies in allowlist mode too since amendment C43 (ruling M7).
                for key in ["quic"] {
                    let keyPath = block.path.appending(key: "network").appending(key: key)
                    out += meaningless(
                        ["network", key], in: block, decider: decider,
                        hint: { removed in
                            decider.byProfile
                                ? "remove \(removed), or use profile open-network"
                                : "remove \(removed), or use network mode open"
                        }, removedPath: keyPath)
                }
            }
        }
        return out
    }

    /// The deciding key of `dimension` for `block`, or `nil` when the file sets neither the
    /// mode nor a known profile for it.
    static func decider(
        _ dimension: Dimension, for block: MeaningFile.RunBlock, in file: MeaningFile
    ) -> Decider? {
        let modePath = KeyPath(dimension.modeKey.map { .key($0) })
        if let located = block.node.locate(modePath), let mode = located.node.string {
            return Decider(
                path: KeyPath(block.path.components + modePath.components),
                mark: located.valueMark, written: mode, mode: mode, byProfile: false)
        }
        if let located = block.node.locate(KeyPath(keys: "profile")),
            let profile = located.node.string,
            let mode = dimension.value(ofProfile: profile)
        {
            return Decider(
                path: block.path.appending(key: "profile"), mark: located.valueMark,
                written: profile, mode: mode, byProfile: true)
        }
        if let fallback = block.fallback, let lower = file.runBlock(at: fallback) {
            return decider(dimension, for: lower, in: file)
        }
        return nil
    }

    /// An error for the key at `relative` in `block` when it is written. Spec is silent on
    /// whether a value equal to the default (such as `quic: false`) is exempt; the plainest
    /// reading of "a key written beside a value" is that writing the key at all is the error.
    private static func meaningless(
        _ relative: [String],
        in block: MeaningFile.RunBlock,
        decider: Decider,
        hint: (String) -> String,
        removedPath: KeyPath
    ) -> [Diagnostic] {
        let relativePath = KeyPath(relative.map { .key($0) })
        guard let located = block.node.locate(relativePath), let keyMark = located.keyMark
        else { return [] }
        let path = KeyPath(block.path.components + relativePath.components)
        return [
            MeaningDiagnostic.make(
                at: keyMark, path: path,
                problem: "has no effect with \(decider.path): \(decider.written)",
                hint: hint(removedPath.description), related: decider.mark, role: .subject)
        ]
    }
}

/// Amendment C69: model Auto picks among the models of the agent's definition, so it needs at
/// least one. `run.agent.model: auto` and `auto.model: apply` are refused for an agent whose
/// definition lists no models (Codex today). The agent is known only at start, so this check
/// takes the effective configuration and the definition's list; the start calls it.
public enum AutoModelChecks {
    /// The value of `run.agent.model` that asks for the pick at start.
    public static let autoValue = "auto"

    /// One refused key, with a message that names the key and never a secret.
    public struct Refusal: Sendable, Equatable {
        public let keyPath: String
        public let message: String
    }

    /// The refusals for an agent whose definition lists `agentModels`, from the effective
    /// configuration `tree` (`{run: ..., auto: ...}`). Empty when the agent lists models, or
    /// when neither key asks for Auto.
    public static func refusals(tree: ConfigNode, agentModels: [String]) -> [Refusal] {
        guard agentModels.isEmpty else { return [] }
        var out: [Refusal] = []
        if tree["run"]?["agent"]?["model"]?.string == autoValue {
            out.append(
                Refusal(
                    keyPath: "run.agent.model",
                    message: "run.agent.model auto is not available for this agent: its "
                        + "definition lists no models to choose from. Name a model, or remove "
                        + "the key."))
        }
        if tree["auto"]?["model"]?.string == "apply" {
            out.append(
                Refusal(
                    keyPath: "auto.model",
                    message: "auto.model apply is not available for this agent: its definition "
                        + "lists no models to choose from. Use suggest or off."))
        }
        return out
    }
}
