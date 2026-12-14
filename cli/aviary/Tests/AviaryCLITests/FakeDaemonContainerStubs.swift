import AviaryKit
import Foundation
import Synchronization

/// The container answers and record of one fake daemon (K8).
struct ContainerFake {
    var supported = true
    var containers: [ContainerRow] = []
    /// The log of each container id, whole; a call gets the bytes after `after`.
    var logs: [String: Data] = [:]
    /// Ids whose next log call answers `missed` once, from the start.
    var missOnce: Set<String> = []
    /// Log calls answered with no bytes before the log is given, as the daemon does before
    /// the VM sends a log it was just asked for.
    var emptyReads = 0
    var listCalls = 0
    var logAfters: [Int] = []
}

/// The container calls of protocol 43 (K5), answered from `containerFake`.
extension FakeDaemon {
    private static let containerFakes = Mutex<[ObjectIdentifier: ContainerFake]>([:])

    /// Reads or changes this daemon's container answers.
    func containerFake<T>(_ body: (inout ContainerFake) -> T) -> T {
        Self.containerFakes.withLock { body(&$0[ObjectIdentifier(self), default: ContainerFake()]) }
    }

    private static func answer<T: Encodable>(
        _ value: T, _ reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        reply(try! XPCEnvelope.encode(value), nil)
    }

    func containers(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ContainersRequest.self, from: request)
        let fake = containerFake { fake -> ContainerFake in
            fake.listCalls += 1
            return fake
        }
        Self.answer(
            ContainersReply(
                runId: decoded.runId, supported: fake.supported,
                containers: fake.supported ? fake.containers : [], listedAt: nil),
            reply)
    }

    func containerLog(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ContainerLogRequest.self, from: request)
        let (fake, missed, empty) = containerFake { fake -> (ContainerFake, Bool, Bool) in
            fake.logAfters.append(decoded.after)
            let empty = fake.emptyReads > 0
            if empty { fake.emptyReads -= 1 }
            return (fake, !empty && fake.missOnce.remove(decoded.id) != nil, empty)
        }
        let log = empty ? Data() : fake.logs[decoded.id] ?? Data()
        let from = missed ? 0 : min(decoded.after, log.count)
        let data = log.subdata(in: from..<min(log.count, from + ContainerLimits.logReplyBytes))
        Self.answer(
            ContainerLogReply(
                runId: decoded.runId, id: decoded.id, supported: fake.supported, data: data,
                next: from + data.count, missed: missed),
            reply)
    }

    func containerAction(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ContainerActionRequest.self, from: request)
        Self.answer(
            ContainerActionReply(runId: decoded.runId, id: decoded.id, action: decoded.action),
            reply)
    }

    func containerImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.answer(ContainerImagesReply(images: [], totalBytes: 0), reply)
    }

    func removeContainerImage(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.answer(ContainerImagesReply(images: [], totalBytes: 0), reply)
    }

    func clearContainerImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.answer(ContainerImagesReply(images: [], totalBytes: 0), reply)
    }
}
