import AviaryKit
import Foundation

/// The keys a file may still hold that this version no longer uses (next version plan, A7):
/// `RunSettingKey.retiredKeys`. The loader takes each one out of the document before the
/// schema pass and gives one notice for it, so an old file still loads, a run never fails on
/// one, and the effective configuration never holds it.
///
/// A key counts where the schema once had it: `run.context.<key>` and `auto.<key>`. A
/// section the removal leaves empty (`run.context`, `auto`) goes too; one that still holds
/// another key stays, so the schema pass names that key as unknown.
public enum RetiredKeys {
    /// What taking the retired keys out of one document found.
    public struct Stripped: Sendable, Equatable {
        /// The document without the retired keys; the document itself when it held none.
        public let document: ConfigDocument
        /// One sentence per retired key found, in file order, without repeats.
        public let notices: [String]
    }

    /// The sentence for `key`.
    public static func notice(for key: String) -> String {
        "\(key) is no longer used and was ignored."
    }

    /// `document` without its retired keys, and a notice for each.
    public static func strip(_ document: ConfigDocument) -> Stripped {
        var notices: [String] = []
        guard case .mapping(let entries) = document.root.value else {
            return Stripped(document: document, notices: [])
        }
        var changed = false
        var out: [ConfigNode.Entry] = []
        for entry in entries {
            switch entry.key {
            case "auto":
                let (node, gone) = removing(
                    entry.value,
                    retired: Set(["auto.context", "auto.memory", "auto.model", "auto.provider"]),
                    prefix: "auto", notices: &notices)
                changed = changed || gone
                if let node { out.append(rebuilt(entry, node)) }
            case "run":
                let (node, gone) = strippedRun(entry.value, notices: &notices)
                changed = changed || gone
                if let node { out.append(rebuilt(entry, node)) }
            default:
                out.append(entry)
            }
        }
        guard changed else { return Stripped(document: document, notices: []) }
        let root = ConfigNode(.mapping(out), mark: document.root.mark)
        var seen = Set<String>()
        let unique = notices.filter { seen.insert($0).inserted }
        return Stripped(
            document: ConfigDocument(
                fileURL: document.fileURL, root: root, textHash: document.textHash),
            notices: unique)
    }

    private static let runKeys = Set(
        ["size", "warnAt", "actAt", "atAct"].map { "run.context.\($0)" })

    private static func rebuilt(_ entry: ConfigNode.Entry, _ node: ConfigNode) -> ConfigNode.Entry {
        ConfigNode.Entry(key: entry.key, keyMark: entry.keyMark, value: node)
    }

    /// `run` without `context.<retired>`.
    private static func strippedRun(_ run: ConfigNode, notices: inout [String])
        -> (ConfigNode?, Bool)
    {
        guard case .mapping(let entries) = run.value,
            entries.contains(where: { $0.key == "context" })
        else { return (run, false) }
        var out: [ConfigNode.Entry] = []
        var changed = false
        for entry in entries {
            if entry.key == "context" {
                let (node, gone) = removing(
                    entry.value, retired: runKeys, prefix: "run.context", notices: &notices)
                changed = changed || gone
                if let node { out.append(rebuilt(entry, node)) }
            } else {
                out.append(entry)
            }
        }
        return (ConfigNode(.mapping(out), mark: run.mark), changed)
    }

    /// `section` without the children named in `retired` (full dotted names under `prefix`).
    /// Nil when nothing is left and something was taken out or the section was empty.
    private static func removing(
        _ section: ConfigNode, retired: Set<String>, prefix: String, notices: inout [String]
    ) -> (ConfigNode?, Bool) {
        guard case .mapping(let entries) = section.value else { return (section, false) }
        var kept: [ConfigNode.Entry] = []
        var gone = false
        for entry in entries {
            let name = "\(prefix).\(entry.key)"
            if retired.contains(name) {
                notices.append(notice(for: name))
                gone = true
            } else {
                kept.append(entry)
            }
        }
        if kept.isEmpty { return (nil, true) }
        return (ConfigNode(.mapping(kept), mark: section.mark), gone)
    }
}
