import AviaryKit
import Foundation

/// Where the keys of this Mac for places and lines are kept: the Keychain, or a table in a test.
public protocol PlaceKeyStore: Sendable {
    func read(_ account: String) throws -> Data?
    func write(_ account: String, _ value: Data) throws
    func delete(_ account: String) throws
}

/// The places that the person added. The list is a file that only the person can read; the keys are in the store of keys.
public actor ClusterPlaces {
    static let maxPlaces = 20

    private let file: URL
    private let keys: any PlaceKeyStore
    private var known: [ClusterPlace]?

    public init(folder: URL, keys: any PlaceKeyStore) {
        file = folder.appendingPathComponent("places.json")
        self.keys = keys
    }

    public func all() throws(AviaryError) -> [ClusterPlace] {
        if let known { return known }
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        do {
            let places = try JSONDecoder().decode([ClusterPlace].self, from: Data(contentsOf: file))
            known = places
            return places
        } catch {
            throw AviaryError(.internal, message: "The list of places cannot be read: \(file.path)")
        }
    }

    public func place(_ id: String) throws(AviaryError) -> ClusterPlace {
        guard let found = try all().first(where: { $0.id == id }) else {
            throw AviaryError(.notFound, message: "There is no such place on this Mac.")
        }
        return found
    }

    /// Adds the place of a file. The file is not needed afterwards, but for that of a token.
    public func add(path: String, name: String) throws(AviaryError) -> ClusterPlace {
        var places = try all()
        guard places.count < Self.maxPlaces else {
            throw AviaryError(
                .invalidState,
                message: "There are \(Self.maxPlaces) places already. Remove one first.")
        }
        let read = try ClusterPlace.read(
            path: path, name: name, id: "place_" + UUID().uuidString.lowercased())
        guard !places.contains(where: { $0.name == read.place.name }) else {
            throw AviaryError(
                .invalidState, message: "There is a place with the name \(read.place.name) already."
            )
        }
        do {
            if let key = read.key { try keys.write(read.place.id, Data(key.utf8)) }
        } catch {
            throw AviaryError(
                .internal, message: "The key of the place could not be kept in the Keychain.")
        }
        places.append(read.place)
        do { try save(places) } catch {
            try? keys.delete(read.place.id)
            throw error
        }
        return read.place
    }

    public func remove(_ id: String) throws(AviaryError) {
        _ = try place(id)
        try save(try all().filter { $0.id != id })
        // What stays in the Keychain opens nothing without the place, so a failure here does not bring the place back.
        try? keys.delete(id)
    }

    func key(of place: ClusterPlace) throws(AviaryError) -> String? {
        do {
            return try keys.read(place.id).flatMap { String(data: $0, encoding: .utf8) }
        } catch {
            throw AviaryError(
                .internal, message: "The key of the place could not be read from the Keychain.")
        }
    }

    private func save(_ places: [ClusterPlace]) throws(AviaryError) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            let folder = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let next = folder.appendingPathComponent(".places.json.new")
            try? FileManager.default.removeItem(at: next)
            guard
                FileManager.default.createFile(
                    atPath: next.path, contents: try encoder.encode(places),
                    attributes: [.posixPermissions: 0o600]), rename(next.path, file.path) == 0
            else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            throw AviaryError(.internal, message: "The list of places could not be saved.")
        }
        known = places
    }
}
