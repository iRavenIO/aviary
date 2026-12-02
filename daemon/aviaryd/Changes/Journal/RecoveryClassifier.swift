/// What a path holds now, as the recovery code found it by walking from the project root
/// without following links (ruling H20).
public enum PresentPathState: Equatable, Sendable {
    case absent
    /// A regular file: SHA-256 as hex digits, and its mode bits as found (not masked).
    case file(hash: String, mode: UInt16)
    case directory
    /// A symlink, a special file, or anything else that is not a regular file or a folder.
    case other
}

/// How recovery judges one planned operation.
public enum RecoveryClass: Equatable, Sendable {
    /// The path equals the state after the operation.
    case done
    /// The path equals the state before the operation.
    case notDone
    /// Anything else: someone else changed the path. Recovery leaves it alone and lists it.
    case foreign
}

/// Judges each planned operation from the present state of its path (ruling H21). The `done`
/// marks of the journal are a hint only and are not an input here.
public enum RecoveryClassifier {
    /// Judges one operation on its own. "Equals after" wins over "equals before".
    public static func classify(
        _ operation: JournalOperation, present: PresentPathState
    ) -> RecoveryClass {
        if matches(present, operation.after) { return .done }
        if matches(present, operation.before) { return .notDone }
        return .foreign
    }

    /// Judges a whole plan. `present[i]` is the state of `plan[i].path`; a missing entry
    /// counts as `foreign`.
    ///
    /// A path can carry more than one operation, such as a file deleted and a folder made in
    /// its place (ruling H11). When the operations on one path chain (each one's after is the
    /// next one's before), the present state is matched against the chain: the operations up
    /// to the matching link are done and the rest are not done; no match makes all of them
    /// foreign. When they do not chain, each one is judged on its own.
    public static func classify(
        plan: [JournalOperation], present: [PresentPathState]
    ) -> [RecoveryClass] {
        var result = [RecoveryClass](repeating: .foreign, count: plan.count)
        // Grouped by the bytes of the path, as SafeFS and SQLite compare them. `String`
        // equality would merge an NFC and an NFD name (review A-8).
        var byPath: [[UInt8]: [Int]] = [:]
        var order: [[UInt8]] = []
        for (index, op) in plan.enumerated() {
            let key = Array(op.path.utf8)
            if byPath[key] == nil { order.append(key) }
            byPath[key, default: []].append(index)
        }
        for path in order {
            guard let indices = byPath[path], let firstIndex = indices.first else { continue }
            guard firstIndex < present.count else { continue }
            let state = present[firstIndex]
            if indices.count == 1 {
                result[firstIndex] = classify(plan[firstIndex], present: state)
                continue
            }
            let chains = zip(indices, indices.dropFirst()).allSatisfy {
                plan[$0.0].after == plan[$0.1].before
            }
            guard chains else {
                for i in indices where i < present.count {
                    result[i] = classify(plan[i], present: present[i])
                }
                continue
            }
            // Links: before of the first, then after of each operation.
            var links: [JournalPathState?] = [plan[firstIndex].before]
            links.append(contentsOf: indices.map { plan[$0].after })
            guard let reached = links.lastIndex(where: { matches(state, $0) }) else {
                continue
            }
            for (position, i) in indices.enumerated() {
                result[i] = position < reached ? .done : .notDone
            }
        }
        return result
    }

    private static func matches(_ present: PresentPathState, _ expected: JournalPathState?) -> Bool
    {
        switch (present, expected) {
        case (.absent, nil):
            return true
        case (.directory, .directory?):
            return true
        case (.file(let h1, let m1), .file(let h2, let m2)?):
            return m1 == m2 && h1.lowercased() == h2
        default:
            return false
        }
    }
}
