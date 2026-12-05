import AviaryKit
import Foundation

/// The checks of `run.ports` (amendment C41, ruling M1 of M5 wave 13) that the schema cannot
/// express:
///
/// - at most `maxCount` entries;
/// - each entry is `guestPort` or `macPort:guestPort`, decimal without leading zeros, each port
///   1 to 65535;
/// - the Mac port is at least `lowestMacPort`; a bare `guestPort` is forwarded from the same
///   Mac port, so a bare port below it is refused too;
/// - no Mac port is listed twice.
///
/// Whether a Mac port is free is checked when the run starts, not here.
public enum PortChecks {
    /// The most forwarded ports a run may have (ruling M1).
    public static let maxCount = 16
    /// The lowest Mac port a run may listen on (ruling M1).
    public static let lowestMacPort = 1024
    /// The highest TCP port.
    public static let highestPort = 65535

    /// One entry of `run.ports`, read.
    public struct Mapping: Sendable, Hashable {
        /// The port the daemon listens on, on `127.0.0.1` and `::1` of the Mac.
        public let macPort: Int
        /// The TCP port inside the VM.
        public let guestPort: Int
    }

    /// The path of the key inside a `run` block.
    static let relative = KeyPath(keys: "ports")

    /// The entry `text` read as a mapping, or `nil` when `entryProblem(_:)` refuses it.
    public static func parse(_ text: String) -> Mapping? {
        guard entryProblem(text) == nil else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard let guest = numbers.last, let mac = numbers.first else { return nil }
        return Mapping(macPort: mac, guestPort: guest)
    }

    /// The plain problem of one entry with its hint, or `nil` when the entry is valid on its
    /// own. Duplicates and the count are checks of the whole list (`checkList`).
    public static func entryProblem(_ text: String) -> (problem: String, hint: String)? {
        let shown = text.debugDescription
        let formHint = "write a port such as 3000, or a Mac port and a guest port such as 8080:3000"
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else {
            return ("\(shown) is not a port or a pair of ports", formHint)
        }
        var ports: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 5, part.allSatisfy({ ("0"..."9").contains($0) })
            else {
                return ("\(shown) is not a port or a pair of ports", formHint)
            }
            guard part == "0" || !part.hasPrefix("0") else {
                return (
                    "\(shown) has a port with a leading zero",
                    "write the port without leading zeros"
                )
            }
            guard let number = Int(part), (1...highestPort).contains(number) else {
                return (
                    "\(shown) names port \(part), which is not between 1 and \(highestPort)",
                    "use a port from 1 to \(highestPort)"
                )
            }
            ports.append(number)
        }
        let mac = ports[0]
        if mac < lowestMacPort {
            let guest = ports[ports.count - 1]
            let suggestion = guest >= lowestMacPort ? "\(guest)" : "\(guest + 8000):\(guest)"
            let bare = parts.count == 1 ? ", the same as its guest port" : ""
            return (
                "\(shown) listens on Mac port \(mac)\(bare), which is below \(lowestMacPort)",
                "pick a Mac port of \(lowestMacPort) or more, such as \(suggestion)"
            )
        }
        return nil
    }

    static func check(_ file: MeaningFile) -> [Diagnostic] {
        var out: [Diagnostic] = []
        for block in file.runBlocks {
            guard let node = block.node.node(at: relative) else { continue }
            out += checkList(KeyPath(block.path.components + relative.components), node)
        }
        return out
    }

    /// Every finding for the list `node` at `listPath`. A value of the wrong shape is skipped:
    /// the schema pass reports it.
    static func checkList(_ listPath: KeyPath, _ node: ConfigNode) -> [Diagnostic] {
        guard let items = node.sequence else { return [] }
        var out: [Diagnostic] = []
        if items.count > maxCount {
            out.append(
                MeaningDiagnostic.make(
                    at: node.mark, path: listPath,
                    problem: "\(items.count) ports are listed; at most \(maxCount) are allowed",
                    hint: "remove ports until \(maxCount) or fewer are left"))
        }
        var seen: [Int: (text: String, mark: SourceMark)] = [:]
        for (index, item) in items.enumerated() {
            guard let text = item.string else { continue }
            let path = listPath.appending(index: index)
            if let found = entryProblem(text) {
                out.append(
                    MeaningDiagnostic.make(
                        at: item.mark, path: path, problem: found.problem, hint: found.hint))
                continue
            }
            guard let mapping = parse(text) else { continue }
            if let earlier = seen[mapping.macPort] {
                out.append(
                    MeaningDiagnostic.make(
                        at: item.mark, path: path,
                        problem:
                            "\(text.debugDescription) listens on Mac port \(mapping.macPort), "
                            + "which \(earlier.text.debugDescription) already uses",
                        hint: "give each entry its own Mac port", related: earlier.mark))
                continue
            }
            seen[mapping.macPort] = (text, item.mark)
        }
        return out
    }
}
