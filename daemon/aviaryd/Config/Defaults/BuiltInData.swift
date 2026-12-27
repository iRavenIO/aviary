import AviaryKit
import Foundation

/// The built-in values of `shared/defaults/defaults.json`, which `go/defaults` reads too. The
/// text is compiled in (`DefaultsData`), so a program of the Mac cannot lack it. A damaged text
/// stops the program at its first use: it never means "no list".
struct BuiltInData: Sendable {
    let tree: ConfigNode
    let standardMemoryCeilingGB: Int
    let standardMemoryTenths: UInt64
    let profiles: [SecurityProfile: ProfileDimensions]
    let bundledAgents: [String]
    let overlay: [V1Defaults.Row]
    let protected: [ProtectedPattern]
    let excludes: [ExcludePattern]

    /// Why the text cannot be used.
    struct Fault: Error {
        let what: String
    }

    static let shared: BuiltInData = {
        do {
            return try BuiltInData(text: DefaultsData.json)
        } catch {
            fatalError("The built-in defaults cannot be used: \(error)")
        }
    }()

    init(text: String) throws {
        let root = try YamsParser().parse(
            Data(text.utf8), fileURL: URL(fileURLWithPath: "/built-in/defaults.json")
        ).root
        func member(_ node: ConfigNode, _ name: String) throws -> ConfigNode {
            guard let found = node.entries?.first(where: { $0.key == name }) else {
                throw Fault(what: "no member \(name)")
            }
            return found.value
        }
        func string(_ node: ConfigNode) throws -> String {
            guard let text = node.string, !text.isEmpty else { throw Fault(what: "not a text") }
            return text
        }
        func items(_ node: ConfigNode) throws -> [ConfigNode] {
            guard case .sequence(let list) = node.value, !list.isEmpty else {
                throw Fault(what: "not a list with entries")
            }
            return list
        }
        func int(_ node: ConfigNode) throws -> Int {
            guard case .int(let number) = node.value, number > 0 else {
                throw Fault(what: "not a number above 0")
            }
            return number
        }
        func flag(_ node: ConfigNode, _ name: String) -> Bool {
            node.entries?.first { $0.key == name }?.value.value == .bool(true)
        }

        tree = try member(root, "tree")
        let memory = try member(root, "standardMemory")
        standardMemoryCeilingGB = try int(member(memory, "ceilingGB"))
        standardMemoryTenths = UInt64(try int(member(memory, "tenthsOfPhysical")))

        let rows = try member(root, "profiles")
        var profiles: [SecurityProfile: ProfileDimensions] = [:]
        for profile in SecurityProfile.allCases {
            let row = try member(rows, profile.rawValue)
            guard
                let filesystem = FilesystemMode(rawValue: try string(member(row, "filesystem"))),
                let network = NetworkMode(rawValue: try string(member(row, "network")))
            else { throw Fault(what: "profile \(profile.rawValue) has an unknown mode") }
            let apply = row.entries?.first { $0.key == "apply" }?.value
            let handling: ChangeHandling
            if let apply {
                guard let mode = ChangeApplyMode(rawValue: try string(apply)) else {
                    throw Fault(what: "profile \(profile.rawValue) has an unknown apply")
                }
                handling = .apply(mode)
            } else {
                handling = .notApplicable(reason: ChangeHandling.directWritesReason)
            }
            profiles[profile] = ProfileDimensions(
                filesystemMode: filesystem, networkMode: network,
                guestUser: GuestUser(try string(member(row, "user"))), changeHandling: handling)
        }
        self.profiles = profiles

        let first = try member(root, "v1")
        bundledAgents = try items(member(first, "bundledAgents")).map(string)
        overlay = try items(member(first, "overlay")).map { row in
            let value = try member(row, "value")
            let typed: V1Defaults.Value
            switch value.value {
            case .bool(let b): typed = .bool(b)
            case .int(let i): typed = .int(i)
            case .mapping(let entries) where entries.isEmpty: typed = .emptyMapping
            default: throw Fault(what: "an overlay value of another kind")
            }
            return V1Defaults.Row(
                key: try string(member(row, "key")), value: typed,
                gateRule: try string(member(row, "gateRule")),
                source: try string(member(row, "source")))
        }

        protected = try items(member(root, "protected")).flatMap { entry in
            guard let group = ProtectedPattern.Group(rawValue: try string(member(entry, "group")))
            else { throw Fault(what: "an unknown group of protected files") }
            let directOnly = flag(entry, "directMountOnly")
            return try items(member(entry, "patterns")).map {
                ProtectedPattern(try string($0), group: group, directMountOnly: directOnly)
            }
        }
        excludes = try items(member(root, "excludes")).map { entry in
            let exceptions = entry.entries?.first { $0.key == "exceptions" }?.value
            return ExcludePattern(
                try string(member(entry, "pattern")),
                exceptions: try exceptions.map { try items($0).map(string) } ?? [],
                onlyWithAuthToken: flag(entry, "onlyWithAuthToken"))
        }
    }

    /// The node at a path of the default tree. The text is checked in tests, so a missing one
    /// stops the program.
    func node(_ path: String...) -> ConfigNode {
        path.reduce(tree) { node, name in
            guard let found = node.entries?.first(where: { $0.key == name }) else {
                fatalError("The built-in defaults have no \(path.joined(separator: "."))")
            }
            return found.value
        }
    }

    /// The texts of the list at a path of the default tree.
    func strings(_ path: String...) -> [String] {
        let node = path.reduce(tree) { node, name in
            node.entries?.first { $0.key == name }?.value ?? node
        }
        guard case .sequence(let list) = node.value, !list.isEmpty else {
            fatalError("The built-in defaults have no list \(path.joined(separator: "."))")
        }
        return list.map { item in
            guard let text = item.string else {
                fatalError("The built-in defaults: not a text in \(path.joined(separator: "."))")
            }
            return text
        }
    }
}
