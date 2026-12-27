import AviaryKit
import Foundation

/// The names of the projects on one page. A project id is the
/// folder's name and a code, such as "pet-shop-0346a5". The code is shown only when two different
/// projects of the page have the same name.
public struct ProjectNames: Sendable, Equatable {
    private let shared: Set<String>

    public init(_ ids: some Sequence<String>) {
        let names = Set(ids).map(Self.name(of:))
        shared = Set(Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }.keys)
    }

    public init(_ runs: [RunSummary]) { self.init(runs.map(\.projectId)) }

    public func shown(_ id: String) -> String {
        let name = Self.name(of: id)
        return shared.contains(name) ? id : name
    }

    /// The id without its code: a dash and six hex digits at the end, as the daemon makes them.
    static func name(of id: String) -> String {
        guard let dash = id.lastIndex(of: "-"), dash > id.startIndex else { return id }
        let code = id[id.index(after: dash)...]
        let isCode = code.count == 6 && code.allSatisfy { "0123456789abcdef".contains($0) }
        return isCode ? String(id[..<dash]) : id
    }
}
