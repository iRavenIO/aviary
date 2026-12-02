import AviaryKit
import Foundation

@testable import AviaryChanges

/// Hashes and builders for the planner tests (AI-1, AI-2).
enum PlanFixture {
    static func hash(_ n: Int) -> String {
        String(format: "%064x", n)
    }

    static let h1 = hash(1)
    static let h2 = hash(2)
    static let h3 = hash(3)

    static func file(_ hash: String, _ mode: UInt16 = 0o644) -> PlanPathState {
        .file(hash: hash, mode: mode)
    }

    static func journal(_ state: PlanPathState) -> JournalPathState? {
        switch state {
        case .file(let hash, let mode): return .file(hash: hash, mode: mode)
        case .directory: return .directory
        default: return nil
        }
    }

    static func added(_ path: String, _ hash: String = h2, mode: UInt16 = 0o644) -> PlanChange {
        PlanChange(path: path, kind: .added, base: .absent, agent: file(hash, mode))
    }

    static func deleted(_ path: String, _ hash: String = h1) -> PlanChange {
        PlanChange(path: path, kind: .deleted, base: file(hash), agent: .absent)
    }

    static func modified(_ path: String, from: String = h1, to: String = h2) -> PlanChange {
        PlanChange(path: path, kind: .modified, base: file(from), agent: file(to))
    }

    static func renamed(_ old: String, _ new: String, _ hash: String = h1) -> PlanChange {
        PlanChange(path: new, kind: .renamed, oldPath: old, base: file(hash), agent: file(hash))
    }

    /// The project's state for `files`, with every folder above them and the listing of each
    /// folder.
    static func project(_ files: [String: PlanPathState]) -> (
        [String: PlanPathState], [String: [String]]
    ) {
        var states = files
        var entries: [String: Set<String>] = [:]
        for path in files.keys {
            let parts = path.split(separator: "/").map(String.init)
            var parent = ""
            for (k, part) in parts.enumerated() {
                entries[parent, default: []].insert(part)
                let here = parent.isEmpty ? part : parent + "/" + part
                if k < parts.count - 1 { states[here] = .directory }
                parent = here
            }
        }
        return (states, entries.mapValues { $0.sorted() })
    }

    static func plan(
        _ changes: [PlanChange], files: [String: PlanPathState] = [:],
        resolutions: [String: ConflictResolution] = [:], checkpointFolders: Set<String> = [],
        seed: UInt64 = 7
    ) -> ApplyPlan {
        let (states, entries) = project(files)
        return ApplyPlanner.plan(
            ApplyPlanInput(
                changes: changes, project: states, folderEntries: entries,
                checkpointFolders: checkpointFolders, resolutions: resolutions, tempSeed: seed))
    }

    static func ops(_ plan: ApplyPlan) -> [String] {
        plan.operations.map { "\($0.op.rawValue) \($0.path)" }
    }

    static func encoded(_ plan: ApplyPlan) throws -> Data {
        var data = Data()
        for op in plan.operations { data.append(try JournalRecord.plan(op).encodedLine()) }
        for file in plan.files { data.append(Data(String(describing: file).utf8)) }
        return data
    }
}
