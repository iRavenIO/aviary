import AviaryKit
import Foundation

/// The container calls of protocol 43 (K5). The CLI does not use them yet (K8); the fake
/// answers an empty list.
extension FakeDaemon {
    private static func answer<T: Encodable>(
        _ value: T, _ reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        reply(try! XPCEnvelope.encode(value), nil)
    }

    func containers(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ContainersRequest.self, from: request)
        Self.answer(
            ContainersReply(runId: decoded.runId, supported: true, containers: [], listedAt: nil),
            reply)
    }

    func containerLog(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ContainerLogRequest.self, from: request)
        Self.answer(
            ContainerLogReply(
                runId: decoded.runId, id: decoded.id, supported: true, data: Data(),
                next: decoded.after, missed: false),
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
