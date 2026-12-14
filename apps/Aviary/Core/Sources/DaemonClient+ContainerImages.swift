import AviaryKit
import Foundation

// MARK: Container image cache (K5, protocol 43)

/// The calls of the Container images tab (next version plan, K7). Tests use a fake.
public protocol ContainerImagesClient: Sendable {
    /// The images in the Mac's container image cache and its total size.
    func containerImages() async throws -> ContainerImagesReply
    /// Removes one image from the cache and returns the list after it.
    func removeContainerImage(repository: String, tag: String) async throws
        -> ContainerImagesReply
    /// Empties the cache and returns the list after it.
    func clearContainerImages() async throws -> ContainerImagesReply
}

/// The list is a read and is tried again; a remove or a clear is not, so it is never sent twice.
extension LiveDaemonClient: ContainerImagesClient {
    public func containerImages() async throws -> ContainerImagesReply {
        try await perform { try await $0.containerImages() }
    }

    public func removeContainerImage(repository: String, tag: String) async throws
        -> ContainerImagesReply
    {
        let request = RemoveContainerImageRequest(repository: repository, tag: tag)
        return try await perform(retry: false) { try await $0.removeContainerImage(request) }
    }

    public func clearContainerImages() async throws -> ContainerImagesReply {
        try await perform(retry: false) { try await $0.clearContainerImages() }
    }
}
