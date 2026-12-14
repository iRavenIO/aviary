import AviaryImages
import AviaryKit
import AviaryRuns
import Foundation

/// The container calls of protocol 43 (next version plan, K5): a run's containers through the
/// coordinator, the Mac's image cache through `RegistryCacheStore` (K3).
protocol ContainerServing: Sendable {
    func containers(run: RunID) async throws(AviaryError) -> ContainersReply
    func log(run: RunID, id: String, after: Int) async throws(AviaryError) -> ContainerLogReply
    func action(run: RunID, id: String, action: ContainerActionKind) async throws(AviaryError)
        -> ContainerActionReply
    func images() async throws(AviaryError) -> ContainerImagesReply
    func removeImage(repository: String, tag: String) async throws(AviaryError)
        -> ContainerImagesReply
    func clearImages() async throws(AviaryError) -> ContainerImagesReply
}

/// The default: every call answers "not available".
struct UnavailableContainers: ContainerServing {
    private static var error: AviaryError {
        AviaryError(.invalidState, message: "Containers are not available in this build.")
    }

    func containers(run: RunID) async throws(AviaryError) -> ContainersReply { throw Self.error }
    func log(run: RunID, id: String, after: Int) async throws(AviaryError) -> ContainerLogReply {
        throw Self.error
    }
    func action(run: RunID, id: String, action: ContainerActionKind) async throws(AviaryError)
        -> ContainerActionReply
    { throw Self.error }
    func images() async throws(AviaryError) -> ContainerImagesReply { throw Self.error }
    func removeImage(repository: String, tag: String) async throws(AviaryError)
        -> ContainerImagesReply
    { throw Self.error }
    func clearImages() async throws(AviaryError) -> ContainerImagesReply { throw Self.error }
}

/// The live calls.
struct LiveContainers: ContainerServing {
    let coordinator: RunCoordinator
    let store: RegistryCacheStore

    func containers(run: RunID) async throws(AviaryError) -> ContainersReply {
        try await coordinator.containers(runId: run)
    }

    func log(run: RunID, id: String, after: Int) async throws(AviaryError) -> ContainerLogReply {
        try await coordinator.containerLog(runId: run, container: id, after: after)
    }

    func action(run: RunID, id: String, action: ContainerActionKind) async throws(AviaryError)
        -> ContainerActionReply
    {
        try await coordinator.containerAction(runId: run, container: id, action: action)
    }

    func images() async throws(AviaryError) -> ContainerImagesReply {
        ContainerRequests.images(of: store)
    }

    func removeImage(repository: String, tag: String) async throws(AviaryError)
        -> ContainerImagesReply
    {
        try ContainerRequests.remove(repository: repository, tag: tag, from: store)
    }

    func clearImages() async throws(AviaryError) -> ContainerImagesReply {
        ContainerRequests.clear(store)
    }
}

/// The checks of the container requests, before anything reaches the coordinator or the
/// cache. A refused request names no value it was given.
enum ContainerRequests {
    /// Every request is small; a larger one is refused before it is decoded.
    static let maxRequestBytes = 4096

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws(AviaryError) -> T {
        guard data.count <= maxRequestBytes else {
            throw AviaryError(.invalidState, message: "The request is too large.")
        }
        do {
            return try XPCEnvelope.decode(type, from: data)
        } catch {
            throw AviaryError(.invalidState, message: "The request is not valid.")
        }
    }

    /// A container id as the guest sends it: 12 to 64 lowercase hexadecimal digits.
    static func checkId(_ id: String) throws(AviaryError) {
        let bytes = Array(id.utf8)
        guard GuestLimits.containerIdBytes.contains(bytes.count),
            bytes.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
        else {
            throw AviaryError(.notFound, message: "The run has no container with that id.")
        }
    }

    /// `after` of a log request: 0 or more.
    static func checkAfter(_ after: Int) throws(AviaryError) {
        guard after >= 0 else {
            throw AviaryError(.invalidState, message: "The log position is not valid.")
        }
    }

    /// Removes one image and returns what is left. The store refuses a name outside the OCI
    /// grammar, so no path is made from it.
    static func remove(repository: String, tag: String, from store: RegistryCacheStore)
        throws(AviaryError) -> ContainerImagesReply
    {
        try store.remove(repository: repository, tag: tag)
        return images(of: store)
    }

    /// Empties the cache and returns what is left: nothing.
    static func clear(_ store: RegistryCacheStore) -> ContainerImagesReply {
        store.clear()
        return images(of: store)
    }

    /// The cache's entries, newest use first, and its size.
    static func images(of store: RegistryCacheStore) -> ContainerImagesReply {
        let images = store.entries()
            .sorted { $0.lastUsed > $1.lastUsed }
            .map {
                ContainerImage(
                    repository: $0.repository, tag: $0.tag, digest: $0.digest,
                    sizeBytes: $0.sizeBytes, lastUsed: $0.lastUsed.epochMicroseconds)
            }
        return ContainerImagesReply(images: images, totalBytes: store.totalBytes())
    }
}
