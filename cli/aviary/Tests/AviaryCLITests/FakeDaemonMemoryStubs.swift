import AviaryKit
import Foundation

/// What the fake daemon keeps for the memory methods (point 20, task K9).
struct MemoryFake {
    var overview = MemoryOverviewReply(rows: [])
    var links = MemoryLinksReply(links: [])
    var proposals = MemoryProposalsReply(proposals: [])
    var file = MemoryFileReply(text: "", sizeBytes: 0, truncated: false)
    /// Project folders `memoryOverview` answers with `notFound`.
    var unknownProjects: Set<String> = []
    /// When set, `decideMemoryProposal` answers with this error.
    var decideError: AviaryError?
    var overviews: [MemoryOverviewRequest] = []
    var reads: [ReadMemoryFileRequest] = []
    var sets: [SetMemoryLinkRequest] = []
    var decisions: [DecideMemoryProposalRequest] = []
}

extension FakeDaemon {
    private func answer(_ value: some Encodable, _ reply: @Sendable (Data?, Data?) -> Void) {
        reply(try! XPCEnvelope.encode(value), nil)
    }

    private func refuse(_ error: AviaryError, _ reply: @Sendable (Data?, Data?) -> Void) {
        reply(nil, try! XPCEnvelope.encode(error))
    }

    func answerMemoryOverview(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(MemoryOverviewRequest.self, from: request)
        let (value, unknown) = memory.withLock { fake in
            fake.overviews.append(decoded)
            return (fake.overview, fake.unknownProjects)
        }
        if let root = decoded.projectRoot, unknown.contains(root) {
            refuse(AviaryError(.notFound, message: "Aviary knows no project at \(root)."), reply)
            return
        }
        answer(value, reply)
    }

    func answerReadMemoryFile(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ReadMemoryFileRequest.self, from: request)
        answer(
            memory.withLock { fake in
                fake.reads.append(decoded)
                return fake.file
            }, reply)
    }

    func answerMemoryLinks(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answer(memory.withLock { $0.links }, reply)
    }

    func answerSetMemoryLink(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(SetMemoryLinkRequest.self, from: request)
        memory.withLock { $0.sets.append(decoded) }
        do {
            try decoded.validate()
        } catch {
            refuse(error, reply)
            return
        }
        let id =
            decoded.members.isEmpty
            ? nil : decoded.linkId ?? MemoryLinkID(ulid: ULID(value: 9)).rawValue
        answer(MemoryLinkDone(linkId: id), reply)
    }

    func answerMemoryProposals(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answer(memory.withLock { $0.proposals }, reply)
    }

    func answerDecideMemoryProposal(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(DecideMemoryProposalRequest.self, from: request)
        let failure = memory.withLock { fake -> AviaryError? in
            fake.decisions.append(decoded)
            return fake.decideError
        }
        if let failure {
            refuse(failure, reply)
        } else {
            answer(MemoryProposalDone(state: .approved), reply)
        }
    }
}
