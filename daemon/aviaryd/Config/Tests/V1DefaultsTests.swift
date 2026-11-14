import Foundation
import Testing

@testable import AviaryConfig

/// The first-version overlay on the built-in defaults (`V1Defaults`): the gate applies to
/// files only, and the product's defaults leave every deferred feature off.
@Suite struct V1DefaultsTests {
    static let memory: UInt64 = 64 * (1 << 30)

    /// The tree as a Global file, which is what the gate needs to see (a `kind` key first).
    static func asGlobalFile(_ tree: ConfigNode) -> ConfigNode {
        let mark = SourceMark(file: BuiltInDefaults.file, line: 0, column: 1)
        let kind = ConfigNode.Entry(
            key: "kind", keyMark: mark, value: ConfigNode(.string("Global"), mark: mark))
        return ConfigNode(.mapping([kind] + (tree.entries ?? [])), mark: tree.mark)
    }

    static func refusedKeys(_ tree: ConfigNode) -> Set<String> {
        Set(VersionGate.check(asGlobalFile(tree)).map(\.keyPath))
    }

    /// Every leaf and every empty collection of a tree, by key path, with its value.
    static func flatten(_ tree: ConfigNode) -> [String: ConfigNode.Value] {
        var out: [String: ConfigNode.Value] = [:]
        tree.walk { path, located in
            guard !path.isRoot else { return }
            switch located.node.value {
            case .mapping(let entries) where !entries.isEmpty: return
            case .sequence(let items) where !items.isEmpty: return
            default: out[path.description] = located.node.value
            }
        }
        return out
    }

    @Test func overlaidTreeTriggersNoRule() {
        let found = VersionGate.check(
            Self.asGlobalFile(V1Defaults.tree(physicalMemory: Self.memory)))
        #expect(found.isEmpty, "\(found.map(\.keyPath))")
    }

    @Test func builtInTreeTriggersExactlyTheOverlayKeys() {
        let refused = Self.refusedKeys(BuiltInDefaults.tree(physicalMemory: Self.memory))
        #expect(!refused.isEmpty)
        #expect(refused == Set(V1Defaults.rows.map(\.key)))
    }

    @Test func everyRowNamesARealGateRule() {
        let ids = Set(VersionGate.rules.map(\.id))
        for row in V1Defaults.rows {
            #expect(ids.contains(row.gateRule), "\(row.key): no gate rule \(row.gateRule)")
            #expect(!row.source.isEmpty, "\(row.key): no source")
        }
        #expect(Set(V1Defaults.rows.map(\.key)).count == V1Defaults.rows.count)
    }

    @Test func everyOverlayKeyExistsAndDiffers() throws {
        let plain = BuiltInDefaults.tree(physicalMemory: Self.memory)
        let overlaid = V1Defaults.tree(physicalMemory: Self.memory)
        for row in V1Defaults.rows {
            let path = try KeyPath(parsing: row.key)
            let before = try #require(plain.node(at: path), "\(row.key) missing from built-in")
            let after = try #require(overlaid.node(at: path), "\(row.key) missing from overlay")
            #expect(before.value != after.value, "\(row.key) does not differ")
        }
    }

    @Test func nothingElseDiffers() {
        let plain = BuiltInDefaults.tree(physicalMemory: Self.memory)
        let overlaid = V1Defaults.tree(physicalMemory: Self.memory)
        let before = Self.flatten(plain)
        let after = Self.flatten(overlaid)
        var changed = Set(before.keys).symmetricDifference(after.keys)
        for (key, value) in before where after[key] != nil && after[key] != value {
            changed.insert(key)
        }
        // A replaced section loses its children: `run.changes.limits.*` leaves are covered by
        // their parent row.
        let keys = Set(V1Defaults.rows.map(\.key))
        let uncovered = changed.filter { path in
            !keys.contains { path == $0 || path.hasPrefix($0 + ".") }
        }
        #expect(uncovered.isEmpty, "\(uncovered.sorted())")
    }

    @Test func marksStayBuiltIn() {
        V1Defaults.tree(physicalMemory: Self.memory).walk { path, located in
            #expect(located.node.mark.file == BuiltInDefaults.file, "\(path)")
        }
    }
}
