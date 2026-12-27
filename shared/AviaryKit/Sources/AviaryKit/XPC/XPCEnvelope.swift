import Foundation

/// What `hello` returns (`hello(clientVersion) -> DaemonInfo`).
public struct DaemonInfo: Codable, Sendable, Equatable, Hashable {
    /// The daemon's protocol version.
    public let protocolVersion: Int
    /// The daemon's own version string.
    // The fields of DaemonInfo are not listed; these two are the least that
    // `hello` needs.
    public let daemonVersion: String
    /// True while the daemon recovers the runs a stopped daemon left; every other call waits
    /// until it ends. Absent from an older daemon, which reads as false.
    public let starting: Bool?

    public init(protocolVersion: Int, daemonVersion: String, starting: Bool? = nil) {
        self.protocolVersion = protocolVersion
        self.daemonVersion = daemonVersion
        self.starting = starting
    }

    /// True when the daemon says it is still starting.
    public var isStarting: Bool { starting == true }

    /// What a client shows while the daemon starts.
    public static let startingText = "Aviary is starting: recovering runs a stopped Aviary left."
}

/// JSON helpers for XPC arguments and replies (Codable structs sent as JSON `Data`).
///
/// Every failure becomes an `AviaryError`. A reply carries either a payload or an error, as two
/// optional `Data` values: the second holds a JSON `AviaryError`.
public enum XPCEnvelope {
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// Encodes a value as JSON. Failure is an `internal` error.
    public static func encode<T: Encodable>(_ value: T) throws(AviaryError) -> Data {
        do {
            return try makeEncoder().encode(value)
        } catch {
            throw AviaryError(.internal, message: "Could not encode a message: \(error)")
        }
    }

    /// Decodes a value from JSON. Failure is an `internal` error.
    public static func decode<T: Decodable>(
        _ type: T.Type = T.self,
        from data: Data
    ) throws(AviaryError) -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw AviaryError(.internal, message: "Could not read a message: \(error)")
        }
    }

    /// Builds the two values of a reply from a result.
    public static func reply<T: Encodable>(
        _ result: Result<T, AviaryError>
    ) -> (payload: Data?, error: Data?) {
        switch result {
        case .success(let value):
            do {
                return (try encode(value), nil)
            } catch {
                return (nil, errorData(error))
            }
        case .failure(let error):
            return (nil, errorData(error))
        }
    }

    /// Reads a reply: an error wins over a payload; two empty values are an `internal` error.
    public static func decodeReply<T: Decodable>(
        _ type: T.Type = T.self,
        payload: Data?,
        error: Data?
    ) throws(AviaryError) -> T {
        if let error {
            throw try decode(AviaryError.self, from: error)
        }
        guard let payload else {
            throw AviaryError(.internal, message: "The daemon sent an empty reply.")
        }
        return try decode(type, from: payload)
    }

    private static func errorData(_ error: AviaryError) -> Data? {
        try? encode(error)
    }
}
