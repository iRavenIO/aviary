import AviaryKit
import Foundation

/// The checks of the values in a policy (ADR 0011, `docs/policy-contract.md`): `force` and
/// `defaults`
/// pass the checks of the Global file, and `image` those of the Project file; a value in `allow`
/// must be one its key takes.
enum PolicyMeaning {
    /// What is wrong with a section. A fault makes the policy invalid; a warning does not.
    struct Findings {
        var faults: [Diagnostic] = []
        var warnings: [Diagnostic] = []
    }

    /// The findings for the section `name`, `force` or `defaults`, each at its key path in the
    /// policy file. In `defaults` every finding is a warning: a level may set another value, and a
    /// run that uses the preset is stopped by itself (`used`).
    static func check(_ section: ConfigNode, name: String) -> Findings {
        var found = look(section)
        // A build refuses these by itself, so they are not among the values a run uses (`used`).
        found.faults += PolicyNetworkChecks.build(section)
        let isForced = name == "force"
        return Findings(
            faults: isForced ? found.faults.map { placed($0, in: name, .error) } : [],
            warnings: (isForced ? found.warnings : found.faults + found.warnings).map {
                placed($0, in: name, .warning)
            })
    }

    /// The values of `policy` in the settings `tree` of one run that the run cannot start with: a
    /// preset nothing took the place of, or the first allowed value of a limit.
    static func used(in tree: ConfigNode, of policy: PolicyDocument) -> [Diagnostic] {
        var written: [Diagnostic] = []
        var ofProfile: [Diagnostic] = []
        for found in look(tree).faults where found.filePath == policy.file {
            let path = try? KeyPath(parsing: found.keyPath)
            let key = KeyPath(path?.keysOnly ?? [])
            if policy.defaults.node(at: key) != nil {
                written.append(placed(found, in: "defaults", .error))
            } else if policy.allowRule(for: key) != nil {
                written.append(placed(found, in: "allow", .error))
            } else {
                // The policy does not write this key: the profile it gives sets it.
                ofProfile.append(placed(found, in: "defaults", .error))
            }
        }
        return written.isEmpty ? ofProfile : written
    }

    /// The findings for a tree shaped like the Global file, with `image` beside it.
    private static func look(_ section: ConfigNode) -> Findings {
        let entries = section.entries ?? []
        var out = Findings()
        for (kind, part) in [
            (ConfigKind.global, entries.filter { $0.key != "image" }),
            (ConfigKind.project, entries.filter { $0.key == "image" }),
        ] where !part.isEmpty {
            let mark = section.mark
            let kindEntry = ConfigNode.Entry(
                key: "kind", keyMark: mark, value: ConfigNode(.string(kind.rawValue), mark: mark))
            let root = ConfigNode(.mapping([kindEntry] + part), mark: mark)
            let file = MeaningFile(root: root, context: context)
            let gate = VersionGate.check(root)
            // One finding for a key: the version's own words come first.
            let named = Set(gate.map(\.keyPath))
            out.faults +=
                gate + MeaningPass.stopping(file).filter { !named.contains($0.keyPath) }
            out.warnings += MeaningPass.withoutEffect(file)
        }
        out.faults += PolicyNetworkChecks.run(section)
        return out
    }

    /// A policy names no project folder, so nothing is read from the disk and the home folder is
    /// never asked for.
    private static let context = MeaningContext(
        homeDirectory: "/", baseDefinitions: ConfigLoader.firstVersionBases,
        fileSystem: LocalMeaningFileSystem())

    private static func placed(
        _ finding: Diagnostic, in section: String, _ severity: Diagnostic.Severity
    ) -> Diagnostic {
        Diagnostic(
            filePath: finding.filePath, line: finding.line, column: finding.column,
            keyPath: section + "." + finding.keyPath, problem: finding.problem,
            hint: finding.hint, relatedLine: finding.relatedLine, severity: severity,
            keyPathRole: finding.keyPathRole)
    }

    /// Why no run of this version can start with `value`, which the key `keys` takes; nil when one
    /// can.
    static func refusal(of value: ConfigNode, for keys: [String]) -> Diagnostic? {
        var tree = value
        for step in keys.reversed() {
            tree = ConfigNode(
                .mapping([ConfigNode.Entry(key: step, keyMark: value.mark, value: tree)]),
                mark: value.mark)
        }
        return check(tree, name: "force").faults.first
    }

    /// Why the key `keys` cannot take `value`, in the words of the schema, or nil when it can. The
    /// schema of a policy is asked with the value forced.
    static func problem(_ value: ConfigNode, for keys: [String]) -> Diagnostic? {
        let mark = value.mark
        func entry(_ key: String, _ value: ConfigNode) -> ConfigNode.Entry {
            ConfigNode.Entry(key: key, keyMark: mark, value: value)
        }
        let steps = ["force"] + keys.map { $0 == "*" ? "probe" : $0 }
        var tree = value
        for step in steps.dropFirst().reversed() {
            tree = ConfigNode(.mapping([entry(step, tree)]), mark: mark)
        }
        let root = ConfigNode(
            .mapping([
                entry("schema", ConfigNode(.int(1), mark: mark)),
                entry("kind", ConfigNode(.string(ConfigKind.policy.rawValue), mark: mark)),
                entry("id", ConfigNode(.string("probe"), mark: mark)),
                entry("version", ConfigNode(.int(1), mark: mark)),
                entry("force", tree),
            ]), mark: mark)
        let path = KeyPath(steps.map { .key($0) }).description
        return SchemaPass.check(root: root, expectedKind: .policy).first { $0.keyPath == path }
    }
}

extension KeyPath {
    /// The steps before the first index of a list: the key that holds the value.
    var keysOnly: [Component] {
        Array(
            components.prefix {
                if case .key = $0 { return true }
                return false
            })
    }
}
