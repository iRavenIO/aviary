import AviaryKit
import AviaryWorkspace
import Foundation

/// The apply planner (rulings H10 to H12, H17 to H19, H21, H33). Pure: it reads no file and
/// keeps no state. The same input gives the same plan, whatever the order of the rows.
///
/// The executor still checks every step against the disk (H17 second check, H20): the plan
/// only says what to do when the project is as the caller observed it.
public enum ApplyPlanner {
    /// Keep both tries `name.aviary.ext`, then `-2` up to this suffix (H18).
    public static let keepBothLimit = 99
    /// Rounds of the check that a row's file or folder in the way is removed by the plan.
    /// After this many, every row that needs such a removal is refused.
    public static let maxDependencyRounds = 16

    public static func plan(_ input: ApplyPlanInput) -> ApplyPlan {
        var planner = Planner(input: input)
        return planner.run()
    }

    /// Case folding and Unicode normalisation, as APFS compares names (H20, AI-6).
    /// ASCII text folds to its lower case and needs no normalisation, so it skips Foundation.
    static func fold(_ text: String) -> String {
        var bytes = Array(text.utf8)
        if bytes.allSatisfy({ $0 < 0x80 }) {
            for i in bytes.indices where bytes[i] >= 0x41 && bytes[i] <= 0x5A { bytes[i] += 0x20 }
            return String(decoding: bytes, as: UTF8.self)
        }
        return text.folding(options: [.caseInsensitive], locale: nil)
            .decomposedStringWithCanonicalMapping
    }

    /// The Keep both name number `n` (1 is the plain form) for `name` (H18).
    ///
    /// Spec is silent on where the extension starts. It is the text after the last dot that
    /// is neither the first nor the last character: `a.tar.gz` gives `a.tar.aviary.gz`,
    /// `.bashrc` gives `.bashrc.aviary`, `Makefile` gives `Makefile.aviary`.
    static func keepBothName(_ name: String, number: Int) -> String {
        let tag = number == 1 ? ".aviary" : ".aviary-\(number)"
        let bytes = Array(name.utf8)
        if let dot = bytes.lastIndex(of: UInt8(ascii: ".")), dot > 0, dot < bytes.count - 1 {
            let stem = String(decoding: bytes[..<dot], as: UTF8.self)
            let ext = String(decoding: bytes[dot...], as: UTF8.self)
            return stem + tag + ext
        }
        return name + tag
    }

    /// Temporary name `seq` of a plan: `.aviary-tmp-` and 16 hex digits, the form of
    /// `ProjectRoot.makeTemporaryName()`. SplitMix64 is a bijection, so the names of one plan
    /// differ from each other.
    static func temporaryName(seed: UInt64, seq: Int) -> String {
        var z = seed &+ UInt64(truncatingIfNeeded: seq + 1) &* 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        let digits = Array("0123456789abcdef".utf8)
        var out = Array(JournalFormat.tempNamePrefix.utf8)
        for shift in stride(from: 60, through: 0, by: -4) {
            out.append(digits[Int((z >> UInt64(shift)) & 0xF)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: - Internals

private struct Slot {
    var path: String
    var parts: [String]
    var fold: String
    var foldParts: [String]
    /// B and A, each `.absent` or `.file`.
    var base: PlanPathState
    var agent: PlanPathState
    var writes: Bool { agent != .absent }
}

private enum ActionKind: Int {
    case delete, write, chmod
}

private struct Action {
    var kind: ActionKind
    var path: String
    var depth: Int
    var before: JournalPathState?
    var after: JournalPathState?
}

private struct Row {
    var change: PlanChange
    var sortKey: [UInt8]
    var slots: [Slot] = []
    var refusal: PlanRefusal?
    var verdict: PlanVerdict = .clean
    var outcome: PlanOutcome = .refused
    var resolution: ConflictResolution?
    var keptBothPath: String?
    var actions: [Action] = []
    /// Folders to create, exact paths.
    var mkdirs: [String] = []
    /// Paths this row needs deleted, or removed as folders, by the same plan.
    var requiredDeletes: [String] = []
    var requiredRmdirs: [String] = []
    var operations: [Int] = []

    var isPlanned: Bool { refusal == nil && outcome == .write }

    mutating func refuse(_ reason: PlanRefusal) {
        if refusal == nil { refusal = reason }
    }
}

private enum SlotStatus {
    case equal, clean, conflict
}

private struct Planner {
    let input: ApplyPlanInput
    var rows: [Row] = []
    /// Folded names per listed folder, built on demand.
    var foldedEntries: [String: [String: [String]]] = [:]

    init(input: ApplyPlanInput) {
        self.input = input
    }

    func y(_ path: String) -> PlanPathState {
        switch input.project[path] ?? .absent {
        case .file(let hash, let mode): return .file(hash: hash, mode: mode & 0o777)
        case let other: return other
        }
    }

    mutating func run() -> ApplyPlan {
        rows = input.changes.map { Self.parse($0, exclusions: input.exclusions) }
        rows.sort { $0.sortKey.lexicographicallyPrecedes($1.sortKey) }
        refuseFoldCollisions()
        refuseUnderWrittenFiles()
        for i in rows.indices where rows[i].refusal == nil { evaluate(i) }
        refuseFolderSpellings()
        nameKeepBoth()
        let removed = resolveDependencies()
        return emit(removedFolders: removed)
    }

    // MARK: Parsing (static checks)

    static func parse(_ change: PlanChange, exclusions: Exclusions) -> Row {
        var row = Row(change: change, sortKey: sortKey(change))
        if let refusal = staticRefusal(change, exclusions: exclusions) {
            row.refusal = refusal
            return row
        }
        let base = normalised(change.base)
        let agent = normalised(change.agent)
        // Paths were checked above, so `slot` cannot fail here.
        func slot(_ path: String, _ b: PlanPathState, _ a: PlanPathState) -> Slot {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(
                String.init)
            let folded = parts.map { ApplyPlanner.fold($0) }
            return Slot(
                path: path, parts: parts, fold: folded.joined(separator: "/"),
                foldParts: folded, base: b, agent: a)
        }
        let isFile: (PlanPathState) -> Bool = {
            if case .file = $0 { return true } else { return false }
        }
        switch change.kind {
        case .added where base == .absent && isFile(agent):
            row.slots = [slot(change.path, .absent, agent)]
        case .deleted where isFile(base) && agent == .absent:
            row.slots = [slot(change.path, base, .absent)]
        case .modified where isFile(base) && isFile(agent):
            row.slots = [slot(change.path, base, agent)]
        case .modeChanged where isFile(base) && isFile(agent) && hash(base) == hash(agent):
            row.slots = [slot(change.path, base, agent)]
        case .renamed where isFile(base) && isFile(agent):
            // H11: one row, applied as a delete of the old path and a write of the new one.
            guard let old = change.oldPath else {
                row.refusal = .invalidInput("a rename without its old path")
                return row
            }
            row.slots = [slot(old, base, .absent), slot(change.path, .absent, agent)]
        default:
            row.refusal = .invalidInput("B and A do not fit the kind \(change.kind.rawValue)")
        }
        return row
    }

    static func staticRefusal(_ change: PlanChange, exclusions: Exclusions) -> PlanRefusal? {
        for flag in [ChangeFlag.notAppliable, .symlink, .special]
        where change.flags.contains(flag) {
            return .flagged(change.reason ?? flag.rawValue)
        }
        if change.kind == .typeChanged { return .typeChanged }
        if change.kind == .renamed {
            guard let old = change.oldPath else {
                return .invalidInput("a rename without its old path")
            }
            if let refusal = pathRefusal(old, exclusions: exclusions) { return refusal }
            if old == change.path {
                return .invalidInput("a rename onto its own path")
            }
        } else if change.oldPath != nil {
            return .invalidInput("an old path on a row that is not a rename")
        }
        if let refusal = pathRefusal(change.path, exclusions: exclusions) { return refusal }
        for state in [change.base, change.agent] {
            switch state {
            case .symlink: return .symlink
            case .other: return .special
            case .directory: return .folder
            case .file(let hash, _) where !isHash(hash):
                return .invalidInput("a hash that is not 64 lowercase hex digits")
            case .file, .absent: break
            }
        }
        return nil
    }

    static func pathRefusal(_ text: String, exclusions: Exclusions) -> PlanRefusal? {
        let parsed: RelativePath
        do {
            parsed = try RelativePath(text)
        } catch SafeFSError.invalidPath(let reason) {
            return .invalidPath(reason)
        } catch {
            return .invalidPath(String(describing: error))
        }
        // Review B-5: the same `.git` test as SafeFS, so such a row is refused at review.
        if parsed.parts.contains(where: ProjectRoot.isGit) { return .gitPath }
        if ProjectRoot.isTemporaryName(parsed.name) { return .temporaryName }
        // Spec is silent on `.npmrc`, `.pypirc` and `.yarnrc.yml` here: by name alone they are
        // not refused, since `av-diff` reads their content and leaves a file with a token out of
        // the change set (H13). Every other excluded name is refused.
        if let reason = exclusions.reason(forPath: text),
            reason != Exclusions.authFileByNameReason
        {
            return .excluded(reason)
        }
        return nil
    }

    static func isHash(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.count == 64
            && bytes.allSatisfy {
                ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                    || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f"))
            }
    }

    static func normalised(_ state: PlanPathState) -> PlanPathState {
        if case .file(let hash, let mode) = state { return .file(hash: hash, mode: mode & 0o777) }
        return state
    }

    static func hash(_ state: PlanPathState) -> String? {
        if case .file(let hash, _) = state { return hash }
        return nil
    }

    static func sortKey(_ change: PlanChange) -> [UInt8] {
        func state(_ s: PlanPathState) -> String {
            switch s {
            case .absent: return "-"
            case .file(let hash, let mode): return "f\(hash)\(mode)"
            case .directory: return "d"
            case .symlink: return "l"
            case .other: return "o"
            }
        }
        var key = Array(change.path.utf8)
        for text in [
            change.oldPath ?? "", change.kind.rawValue, state(change.base), state(change.agent),
            change.flags.sorted().map(\.rawValue).joined(separator: ","), change.reason ?? "",
        ] {
            key.append(0)
            key.append(contentsOf: text.utf8)
        }
        return key
    }

    // MARK: Cross-row checks

    /// Two rows that name one path, or two paths that fold to one, are both refused. The one
    /// pair allowed is a delete and a write of names that differ only in case or form, so a
    /// case change works (deletes come first, H19).
    mutating func refuseFoldCollisions() {
        var groups: [String: [(row: Int, slot: Int)]] = [:]
        for i in rows.indices where rows[i].refusal == nil {
            for s in rows[i].slots.indices {
                groups[rows[i].slots[s].fold, default: []].append((i, s))
            }
        }
        var bad: [(row: Int, other: String)] = []
        for (_, members) in groups where Set(members.map(\.row)).count > 1 {
            if members.count == 2 {
                let a = rows[members[0].row].slots[members[0].slot]
                let b = rows[members[1].row].slots[members[1].slot]
                if a.writes != b.writes && a.path != b.path { continue }
            }
            for m in members {
                let others = members.filter { $0.row != m.row }.map {
                    rows[$0.row].slots[$0.slot].path
                }
                bad.append((m.row, others.min(by: Self.bytesBefore) ?? ""))
            }
        }
        applyRefusals(bad) { .collidesWithOtherChange($0) }
    }

    /// A row whose path lies under a path another row writes as a file is refused, with that
    /// other row.
    mutating func refuseUnderWrittenFiles() {
        var owners: [String: Int] = [:]
        for i in rows.indices where rows[i].refusal == nil {
            for slot in rows[i].slots where slot.writes { owners[slot.fold] = i }
        }
        var bad: [(row: Int, other: String)] = []
        for i in rows.indices where rows[i].refusal == nil {
            for slot in rows[i].slots where slot.writes && slot.parts.count > 1 {
                var prefix = ""
                for k in 0..<(slot.foldParts.count - 1) {
                    prefix = k == 0 ? slot.foldParts[0] : prefix + "/" + slot.foldParts[k]
                    if let owner = owners[prefix], owner != i {
                        let exact = slot.parts[0...k].joined(separator: "/")
                        bad.append((i, exact))
                        bad.append((owner, exact))
                    }
                }
            }
        }
        applyRefusals(bad) { .underWrittenFile($0) }
    }

    /// Sets each refusal once, choosing the smallest detail per row so the result does not
    /// depend on dictionary order.
    mutating func applyRefusals(
        _ list: [(row: Int, other: String)], _ make: (String) -> PlanRefusal
    ) {
        var best: [Int: String] = [:]
        for (row, other) in list {
            if let current = best[row], !Self.bytesBefore(other, current) { continue }
            best[row] = other
        }
        for (row, other) in best { rows[row].refuse(make(other)) }
    }

    static func bytesBefore(_ a: String, _ b: String) -> Bool {
        a.utf8.lexicographicallyPrecedes(b.utf8)
    }

    // MARK: One row against Y (H17, H18)

    mutating func evaluate(_ i: Int) {
        var row = rows[i]
        var effective: [PlanPathState] = []
        var statuses: [SlotStatus] = []
        for slot in row.slots {
            // Folders on the path must be folders, or a file this plan deletes.
            var prefix = ""
            for k in 0..<(slot.parts.count - 1) {
                prefix = k == 0 ? slot.parts[0] : prefix + "/" + slot.parts[k]
                switch y(prefix) {
                case .directory, .absent: break
                case .file where slot.writes: break
                case .file, .symlink, .other:
                    rows[i].refuse(.folderOnPathNotFolder(prefix))
                    return
                }
            }
            var current = y(slot.path)
            // On a volume that ignores case, the caller's lookup of `README.md` can return
            // `Readme.md`. When the folder's listing lacks the exact name, Y is absent here and
            // the other name is handled as a collision (AI-6).
            if current != .absent,
                let index = folded(slot.parts.dropLast().joined(separator: "/")),
                index[slot.foldParts[slot.foldParts.count - 1]]?.contains(
                    slot.parts[slot.parts.count - 1]) != true
            {
                current = .absent
            }
            switch current {
            case .file, .absent: break
            case .directory where slot.writes:
                // A folder that became a file (H11): allowed only if the plan removes it.
                row.requiredRmdirs.append(slot.path)
                current = .absent
            case .directory, .symlink, .other:
                rows[i].refuse(.projectPathNotRegular)
                return
            }
            effective.append(current)
            if current == slot.agent {
                statuses.append(.equal)
            } else if current == slot.base {
                statuses.append(.clean)
            } else {
                statuses.append(.conflict)
            }
        }

        if statuses.contains(where: { if case .conflict = $0 { return true } else { return false } }
        ) {
            row.verdict = .conflict
        } else if statuses.contains(where: {
            if case .clean = $0 { return true } else { return false }
        }) {
            row.verdict = .clean
        } else {
            row.verdict = .alreadyEqual
        }

        switch row.verdict {
        case .alreadyEqual:
            row.outcome = .markApplied
            row.requiredRmdirs = []
        case .clean:
            row.outcome = .write
            for (s, status) in statuses.enumerated() where status == .clean {
                addAction(&row, slot: row.slots[s], current: effective[s])
            }
        case .conflict:
            let choice = input.resolutions[row.change.path]
            row.resolution = choice
            switch choice {
            case nil:
                row.outcome = .unresolved
            case .keepMine:
                row.outcome = .skipped
            case .takeAgents:
                row.outcome = .write
                for (s, status) in statuses.enumerated() where status != .equal {
                    addAction(&row, slot: row.slots[s], current: effective[s])
                }
            case .keepBoth:
                // H18: not offered when A or Y is absent. A folder in the way counts as Y absent.
                let offered = statuses.indices.allSatisfy { s in
                    statuses[s] != .conflict
                        || (row.slots[s].writes && effective[s] != .absent
                            && row.requiredRmdirs.isEmpty)
                }
                if offered {
                    row.outcome = .write
                    for (s, status) in statuses.enumerated() where status == .clean {
                        addAction(&row, slot: row.slots[s], current: effective[s])
                    }
                    // The conflicting write is named in `nameKeepBoth`.
                } else {
                    row.resolution = nil
                    row.outcome = .keepBothNotOffered
                }
            }
        case .notAppliable:
            break
        }
        if row.outcome != .write {
            row.actions = []
            row.mkdirs = []
            row.requiredDeletes = []
            row.requiredRmdirs = []
        }
        rows[i] = row
    }

    /// Adds the write, chmod or delete that moves `current` to A, and what it needs.
    mutating func addAction(_ row: inout Row, slot: Slot, current: PlanPathState) {
        let before = Self.journalState(current)
        guard slot.writes else {
            row.actions.append(
                Action(
                    kind: .delete, path: slot.path, depth: slot.parts.count, before: before,
                    after: nil))
            return
        }
        if let before, case .file(let h, _) = before, h == Self.hash(slot.agent) {
            row.actions.append(
                Action(
                    kind: .chmod, path: slot.path, depth: slot.parts.count, before: before,
                    after: Self.journalState(slot.agent)))
            return
        }
        row.actions.append(
            Action(
                kind: .write, path: slot.path, depth: slot.parts.count, before: before,
                after: Self.journalState(slot.agent)))
        addFolderNeeds(&row, parts: slot.parts, newName: before == nil)
    }

    /// Folders to create above a new file, and names in the way that fold to the same one.
    mutating func addFolderNeeds(_ row: inout Row, parts: [String], newName: Bool) {
        var prefix = ""
        var parent = ""
        for k in 0..<(parts.count - 1) {
            prefix = k == 0 ? parts[0] : prefix + "/" + parts[k]
            switch y(prefix) {
            case .directory:
                break
            case .file:
                row.requiredDeletes.append(prefix)
                row.mkdirs.append(prefix)
            default:
                row.mkdirs.append(prefix)
                addCollisions(&row, folder: parent, name: parts[k])
            }
            parent = prefix
        }
        if newName { addCollisions(&row, folder: parent, name: parts[parts.count - 1]) }
    }

    /// AI-6: an entry of `folder` with a different name that folds to `name` must be deleted
    /// by this plan, or the row is refused.
    mutating func addCollisions(_ row: inout Row, folder: String, name: String) {
        guard let index = folded(folder) else { return }
        for entry in index[ApplyPlanner.fold(name)] ?? [] where entry != name {
            row.requiredDeletes.append(folder.isEmpty ? entry : folder + "/" + entry)
        }
    }

    mutating func folded(_ folder: String) -> [String: [String]]? {
        if let cached = foldedEntries[folder] { return cached }
        guard let names = input.folderEntries[folder] else { return nil }
        var index: [String: [String]] = [:]
        for name in names { index[ApplyPlanner.fold(name), default: []].append(name) }
        foldedEntries[folder] = index
        return index
    }

    static func journalState(_ state: PlanPathState) -> JournalPathState? {
        switch state {
        case .file(let hash, let mode): return .file(hash: hash, mode: mode & 0o777)
        case .directory: return .directory
        default: return nil
        }
    }

    // MARK: Folders created by two rows

    /// Two rows that create folders spelled differently but folding to one are refused.
    mutating func refuseFolderSpellings() {
        var spellings: [String: Set<String>] = [:]
        var users: [String: [Int]] = [:]
        for i in rows.indices where rows[i].isPlanned {
            for folder in rows[i].mkdirs {
                let key = ApplyPlanner.fold(folder)
                spellings[key, default: []].insert(folder)
                users[key, default: []].append(i)
            }
        }
        var bad: [(row: Int, other: String)] = []
        for (key, names) in spellings where names.count > 1 {
            let first = names.min(by: Self.bytesBefore) ?? key
            for i in users[key] ?? [] { bad.append((i, first)) }
        }
        applyRefusals(bad) { .collidesWithOtherChange($0) }
    }

    // MARK: Keep both (H18)

    mutating func nameKeepBoth() {
        let wanted = rows.indices.filter { rows[$0].isPlanned && rows[$0].resolution == .keepBoth }
        guard !wanted.isEmpty else { return }
        var taken = Set<String>()
        for path in input.project.keys { taken.insert(ApplyPlanner.fold(path)) }
        for (folder, names) in input.folderEntries {
            for name in names {
                taken.insert(ApplyPlanner.fold(folder.isEmpty ? name : folder + "/" + name))
            }
        }
        for row in rows {
            for slot in row.slots { taken.insert(slot.fold) }
            for folder in row.mkdirs { taken.insert(ApplyPlanner.fold(folder)) }
        }
        for i in wanted {
            var row = rows[i]
            // Only the write slot can conflict under Keep both (see `evaluate`).
            guard
                let slot = row.slots.first(where: { $0.writes }),
                !row.actions.contains(where: { $0.path == slot.path })
            else { continue }
            let folder = slot.parts.dropLast().joined(separator: "/")
            var chosen: String?
            for number in 1...ApplyPlanner.keepBothLimit {
                let name = ApplyPlanner.keepBothName(
                    slot.parts[slot.parts.count - 1], number: number)
                let path = folder.isEmpty ? name : folder + "/" + name
                guard name.utf8.count <= RelativePath.maxPartBytes,
                    path.utf8.count <= RelativePath.maxBytes,
                    Self.pathRefusal(path, exclusions: input.exclusions) == nil,
                    !taken.contains(ApplyPlanner.fold(path))
                else { continue }
                chosen = path
                break
            }
            if let chosen {
                taken.insert(ApplyPlanner.fold(chosen))
                row.keptBothPath = chosen
                row.actions.append(
                    Action(
                        kind: .write, path: chosen, depth: slot.parts.count, before: nil,
                        after: Self.journalState(slot.agent)))
            } else {
                row.outcome = .keepBothNoFreeName
                row.actions = []
                row.mkdirs = []
                row.requiredDeletes = []
                row.requiredRmdirs = []
            }
            rows[i] = row
        }
    }

    // MARK: Files and folders in the way

    /// Refuses rows whose required deletes or folder removals the plan does not make, until
    /// nothing changes. Returns the folders the plan removes.
    mutating func resolveDependencies() -> Set<String> {
        var round = 0
        while true {
            let deletes = plannedDeletes()
            let removed = removableFolders(deletes: deletes)
            var changed = false
            for i in rows.indices where rows[i].isPlanned {
                if round >= ApplyPlanner.maxDependencyRounds {
                    if let p = rows[i].requiredDeletes.first ?? rows[i].requiredRmdirs.first {
                        rows[i].refuse(.blockedBy(p))
                        changed = true
                    }
                } else if let p = rows[i].requiredDeletes.sorted(by: Self.bytesBefore).first(
                    where: { !deletes.contains($0) })
                {
                    rows[i].refuse(.blockedBy(p))
                    changed = true
                } else if let p = rows[i].requiredRmdirs.sorted(by: Self.bytesBefore).first(
                    where: { !removed.contains($0) })
                {
                    rows[i].refuse(.blockedBy(p))
                    changed = true
                }
            }
            if !changed { return removed }
            round += 1
        }
    }

    func plannedDeletes() -> Set<String> {
        var out = Set<String>()
        for row in rows where row.isPlanned {
            for action in row.actions where action.kind == .delete { out.insert(action.path) }
        }
        return out
    }

    /// H19: folders that the plan empties and that are absent from the checkpoint, never a
    /// folder above a planned write or folder creation, never the root.
    func removableFolders(deletes: Set<String>) -> Set<String> {
        var keep = Set<String>()
        for row in rows where row.isPlanned {
            for folder in row.mkdirs { keep.insert(ApplyPlanner.fold(folder)) }
            for action in row.actions where action.kind != .delete {
                var prefix = ""
                let parts = action.path.split(separator: "/").map { ApplyPlanner.fold(String($0)) }
                for part in parts.dropLast() {
                    prefix = prefix.isEmpty ? part : prefix + "/" + part
                    keep.insert(prefix)
                }
            }
        }
        var candidates = Set<String>()
        for path in deletes {
            var prefix = ""
            for part in path.split(separator: "/").dropLast() {
                prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
                candidates.insert(prefix)
            }
        }
        let ordered = candidates.sorted(by: Self.deepestFirst)
        var removed = Set<String>()
        for folder in ordered {
            guard y(folder) == .directory, !input.checkpointFolders.contains(folder),
                !keep.contains(ApplyPlanner.fold(folder)),
                let entries = input.folderEntries[folder], !entries.isEmpty,
                entries.allSatisfy({
                    let child = folder + "/" + $0
                    return deletes.contains(child) || removed.contains(child)
                })
            else { continue }
            removed.insert(folder)
        }
        return removed
    }

    static func depth(_ path: String) -> Int {
        path.utf8.reduce(1) { $1 == UInt8(ascii: "/") ? $0 + 1 : $0 }
    }

    static func deepestFirst(_ a: String, _ b: String) -> Bool {
        let (da, db) = (depth(a), depth(b))
        return da != db ? da > db : bytesBefore(a, b)
    }

    static func shallowestFirst(_ a: String, _ b: String) -> Bool {
        let (da, db) = (depth(a), depth(b))
        return da != db ? da < db : bytesBefore(a, b)
    }

    // MARK: Output (H19, H21)

    mutating func emit(removedFolders: Set<String>) -> ApplyPlan {
        var deletes: [(Int, Action)] = []
        var writes: [(Int, Action)] = []
        var chmods: [(Int, Action)] = []
        var mkdirs = Set<String>()
        for i in rows.indices where rows[i].isPlanned {
            for action in rows[i].actions {
                switch action.kind {
                case .delete: deletes.append((i, action))
                case .write: writes.append((i, action))
                case .chmod: chmods.append((i, action))
                }
            }
            mkdirs.formUnion(rows[i].mkdirs)
        }
        deletes.sort { Self.deepestFirst($0.1.path, $1.1.path) }
        writes.sort { Self.bytesBefore($0.1.path, $1.1.path) }
        chmods.sort { Self.bytesBefore($0.1.path, $1.1.path) }

        var operations: [JournalOperation] = []
        func add(
            _ op: JournalOperationKind, _ path: String, _ before: JournalPathState?,
            _ after: JournalPathState?, row: Int?
        ) {
            let seq = operations.count
            let temp: String? =
                op == .write || op == .delete
                ? ApplyPlanner.temporaryName(seed: input.tempSeed, seq: seq) : nil
            operations.append(
                JournalOperation(
                    seq: seq, op: op, path: path, before: before, after: after, tempName: temp))
            if let row { rows[row].operations.append(seq) }
        }
        for (i, a) in deletes { add(.delete, a.path, a.before, a.after, row: i) }
        for folder in removedFolders.sorted(by: Self.deepestFirst) {
            add(.rmdir, folder, .directory, nil, row: nil)
        }
        for folder in mkdirs.sorted(by: Self.shallowestFirst) {
            add(.mkdir, folder, nil, .directory, row: nil)
        }
        for (i, a) in writes { add(.write, a.path, a.before, a.after, row: i) }
        for (i, a) in chmods { add(.chmod, a.path, a.before, a.after, row: i) }

        let files = rows.map { row -> PlannedFile in
            let refused = row.refusal
            return PlannedFile(
                path: row.change.path, oldPath: row.change.oldPath,
                verdict: refused.map { .notAppliable($0) } ?? row.verdict,
                resolution: refused == nil ? row.resolution : nil,
                outcome: refused == nil ? row.outcome : .refused,
                keptBothPath: refused == nil ? row.keptBothPath : nil,
                operations: refused == nil ? row.operations.sorted() : [])
        }
        return ApplyPlan(files: files, operations: operations)
    }
}
