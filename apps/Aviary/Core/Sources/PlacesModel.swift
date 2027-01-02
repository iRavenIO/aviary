import AviaryKit
import Foundation
import Observation

/// The clusters that the person added, for the New Run sheet and the Settings.
@MainActor @Observable
public final class PlacesModel {
    public private(set) var places: [RunPlace] = []
    public private(set) var isLoaded = false
    public private(set) var isBusy = false
    /// The daemon's refusal of the last call, as text.
    public private(set) var errorText: String?

    @ObservationIgnored private let client: (any PlacesClient)?

    public init(client: (any PlacesClient)?) { self.client = client }

    public func load() async { _ = await send(PlacesRequest()) }

    /// Adds the cluster of a place file. Its name is that of the file until the person changes it.
    /// Returns the new place, or nil.
    @discardableResult
    public func add(path: String, name: String) async -> RunPlace? {
        let before = Set(places.map(\.id))
        let named = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = named.isEmpty ? Self.name(ofFile: path) : named
        guard await send(PlacesRequest(add: .init(path: path, name: name))) else { return nil }
        return places.first { !before.contains($0.id) }
    }

    public func remove(_ place: RunPlace) async { _ = await send(PlacesRequest(remove: place.id)) }

    public func clearError() { errorText = nil }

    private func send(_ request: PlacesRequest) async -> Bool {
        guard let client, !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        do {
            places = try await client.places(request).places
            isLoaded = true
            errorText = nil
            return true
        } catch {
            errorText = AppModel.describe(error)
            return false
        }
    }

    nonisolated static func name(ofFile path: String) -> String {
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return name.isEmpty ? "Cluster" : name
    }
}
