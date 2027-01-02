import AviaryKit
import Foundation

// MARK: Runs on a cluster (protocol 70)

/// The calls for the clusters of the person and the live folder of a run there. Tests use a fake.
public protocol PlacesClient: Sendable {
    /// Lists the places, after `request` added or removed one.
    func places(_ request: PlacesRequest) async throws -> PlacesReply
    /// Decides what waits in the live folder of a run, or undoes what the run changed there.
    func runFolder(_ request: RunFolderRequest) async throws -> RunFolderReply
}

/// Only the plain list is tried again: an add, a remove or a decision is never sent twice.
extension LiveDaemonClient: PlacesClient {
    public func places(_ request: PlacesRequest) async throws -> PlacesReply {
        try await perform(retry: request == PlacesRequest()) { try await $0.places(request) }
    }

    public func runFolder(_ request: RunFolderRequest) async throws -> RunFolderReply {
        try await perform(retry: false) { try await $0.runFolder(request) }
    }
}
