import AviaryKit
import Foundation

/// What the fake daemon answers to the Changes methods, and which runs it was asked about. Only
/// `changeSets` is served: the CLI reads the counts and applies nothing.
struct ChangeFake {
    /// The change sets of each run id. A run id that is not here is unknown (`notFound`).
    var sets: [String: [ChangeSetSummary]] = [:]
    var asked: [String] = []
}

extension FakeDaemon {
    private static var changesNotServed: Data {
        try! XPCEnvelope.encode(AviaryError(.internal, message: "not used"))
    }

    func changeSets(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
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
        reply(nil, Self.changesNotServed)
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
        reply(nil, Self.changesNotServed)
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
