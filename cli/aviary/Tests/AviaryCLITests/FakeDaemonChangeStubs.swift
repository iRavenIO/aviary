import AviaryKit
import Foundation

/// What the fake daemon answers to the Changes methods, and which runs it was asked about. Only
/// what reads is served: the CLI applies nothing.
struct ChangeFake {
    /// The change sets of each run id. A run id that is not here is unknown (`notFound`).
    var sets: [String: [ChangeSetSummary]] = [:]
    var asked: [String] = []
    /// The rows `changeSet` hands out, `pageSize` at a time, and the diffs of `fileDiff` by path.
    var rows: [ChangeRow] = []
    var pageSize = 2
    /// Methods that never answer.
    var silent: Set<String> = []
    /// Paths `fileDiff` never answers for.
    var silentPaths: Set<String> = []
    var diffs: [String: FileDiffReply] = [:]
}

extension FakeDaemon {
    private static var changesNotServed: Data {
        try! XPCEnvelope.encode(AviaryError(.internal, message: "not used"))
    }

    func changeSets(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        if changes.withLock({ $0.silent.contains("changeSets") }) { return }
        let found = changes.withLock { fake -> [ChangeSetSummary]? in
            fake.asked.append(runId)
            return fake.sets[runId]
        }
        if let found {
            reply(try! XPCEnvelope.encode(found), nil)
        } else {
            reply(
                nil,
                try! XPCEnvelope.encode(AviaryError(.notFound, message: "No such run.")))
        }
    }

    func changeSet(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let asked = try! XPCEnvelope.decode(ChangeSetRequest.self, from: request)
        let page = changes.withLock { fake -> ChangeSetPage? in
            guard let summary = fake.sets[asked.runId]?.last else { return nil }
            let start = asked.after.flatMap { after in
                fake.rows.firstIndex { $0.change.path == after }.map { $0 + 1 }
            }
            let rows = Array(fake.rows.dropFirst(start ?? 0).prefix(fake.pageSize))
            let more = (start ?? 0) + rows.count < fake.rows.count
            return ChangeSetPage(
                summary: summary, rows: rows, nextAfter: more ? rows.last?.change.path : nil)
        }
        if let page {
            reply(try! XPCEnvelope.encode(page), nil)
        } else {
            reply(nil, Self.changesNotServed)
        }
    }

    func apply(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.changesNotServed)
    }

    func discard(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.changesNotServed)
    }

    func undo(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.changesNotServed)
    }

    func fileDiff(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let asked = try! XPCEnvelope.decode(FileDiffRequest.self, from: request)
        if changes.withLock({ $0.silent.contains("fileDiff") }) { return }
        if changes.withLock({ $0.silentPaths.contains(asked.path) }) { return }
        if let diff = changes.withLock({ $0.diffs[asked.path] }) {
            reply(try! XPCEnvelope.encode(diff), nil)
        } else {
            reply(nil, Self.changesNotServed)
        }
    }

    func fileHistory(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.changesNotServed)
    }

    func deleteRun(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.changesNotServed)
    }

    func runDiskUse(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.changesNotServed)
    }

    func fileVersionDiff(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.changesNotServed)
    }

    func resumeApply(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.changesNotServed)
    }
}
