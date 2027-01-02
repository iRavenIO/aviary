import AviaryKit
import Foundation

/// How a helper starts. In the daemon it is `RemoteHelper.start`, in a test a peer of the test.
public struct RemoteLaunch: Sendable {
    public struct Started: Sendable {
        public var connection: RemoteConnection
        /// The folder of this helper, for what is too large for a message.
        public var folder: String
        /// Ends the process and removes its folder.
        public var end: @Sendable () async -> Void

        public init(
            connection: RemoteConnection, folder: String, end: @escaping @Sendable () async -> Void
        ) {
            self.connection = connection
            self.folder = folder
            self.end = end
        }
    }
    /// A folder of the person for a run with a live copy, and the one of what that copy keeps.
    public struct Folder: Sendable, Equatable {
        public var project: String
        public var state: String
    }

    public var start:
        @Sendable (_ place: ClusterPlace, _ folder: Folder?, _ resources: Bool)
            async throws(AviaryError) -> Started

    public init(
        start:
            @escaping @Sendable (ClusterPlace, Folder?, Bool) async throws(AviaryError) -> Started
    ) { self.start = start }
}

struct Nothing: Codable, Sendable {}

/// One helper with its place open. It is started when it is needed, and again when it ended.
actor PlaceSession {
    let place: ClusterPlace
    private let places: ClusterPlaces
    private let launch: RemoteLaunch
    private let folder: RemoteLaunch.Folder?
    private let resources: Bool
    private var started: RemoteLaunch.Started?
    private var starting: Task<RemoteLaunch.Started, any Error>?
    private var token: String?

    init(
        place: ClusterPlace, places: ClusterPlaces, launch: RemoteLaunch,
        folder: RemoteLaunch.Folder? = nil, resources: Bool = false
    ) {
        self.place = place
        self.places = places
        self.launch = launch
        self.folder = folder
        self.resources = resources
    }

    /// The helper, with the token as it is now.
    func helper() async throws -> RemoteLaunch.Started {
        if let started, started.connection.isOpen {
            let now = try place.token()
            if now != token {
                struct Token: Encodable, Sendable { var token: String }
                _ = try await started.connection.request("token", Token(token: now ?? ""))
                token = now
            }
            return started
        }
        if let starting { return try await starting.value }
        let old = started
        started = nil
        let task = Task { () async throws -> RemoteLaunch.Started in
            await old?.end()
            let key = try await places.key(of: place)
            let now = try place.token()
            let new = try await launch.start(place, folder, resources)
            do {
                _ = try await new.connection.request("open", place.opening(key: key, token: now))
            } catch {
                await new.end()
                throw error
            }
            token = now
            return new
        }
        starting = task
        defer { starting = nil }
        let new = try await task.value
        started = new
        return new
    }

    func request(_ type: String, _ body: some Encodable & Sendable) async throws -> Data {
        try await helper().connection.request(type, body)
    }

    func close() async {
        starting?.cancel()
        let old = started
        started = nil
        await old?.end()
    }
}

/// A new key of this Mac for a place. Its public half is what an administrator writes into a `RunAccess`.
public struct NewPlaceKey: Decodable, Sendable {
    public var key: String
    public var publicKey: String

    enum CodingKeys: String, CodingKey {
        case key
        case publicKey = "public_key"
    }
}
