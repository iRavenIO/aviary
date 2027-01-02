import AviaryKit
import Foundation

/// A place of a team beside this Mac, as its file says it: where it is, and which keys its core proves itself with.
/// The key of this Mac for it is not here. It is in the Keychain.
public struct ClusterPlace: Codable, Sendable, Equatable {
    public var id: String
    /// The name that the person gave. It is never text of the place.
    public var name: String
    public var server: String?
    public var relay: String?
    public var api: String?
    public var namespace: String?
    public var fingerprint: String
    public var identity: String
    public var ca: String?
    public var createdBy: String?
    /// The file with the token, read again for each use, since a cluster renews it. Its content is kept nowhere.
    public var tokenFile: String?

    /// Where the cluster is, for the person to tell two places apart.
    public var address: String { server ?? relay ?? api ?? "" }

    /// What of it goes to the helper in `open`.
    struct Opening: Encodable, Sendable {
        struct Place: Encodable, Sendable {
            var server, relay, ca: String?
            var fingerprint, identity: String
            var createdBy, api, namespace: String?

            enum CodingKeys: String, CodingKey {
                case server, relay, ca, fingerprint, identity, api, namespace
                case createdBy = "created_by"
            }
        }
        var place: Place
        var key, token: String?
    }

    func opening(key: String?, token: String?) -> Opening {
        Opening(
            place: .init(
                server: server, relay: relay, ca: ca, fingerprint: fingerprint, identity: identity,
                createdBy: createdBy, api: api, namespace: namespace), key: key, token: token)
    }

    /// The port of a relay on this Mac, which the sandbox of the helper has to open. Nil for every other address.
    public var relayPort: UInt16? {
        for address in [server, relay, api] {
            guard let address, let parts = URLComponents(string: address),
                let host = parts.host, ["localhost", "127.0.0.1", "[::1]"].contains(host)
            else { continue }
            return UInt16(exactly: parts.port ?? 443)
        }
        return nil
    }
}

/// What the file of a place gives: the place, and the key that goes to the Keychain.
public struct ReadClusterPlace: Sendable {
    public var place: ClusterPlace
    public var key: String?
}

extension ClusterPlace {
    /// The largest file of a place and the largest file that it names.
    static let maxFile = 1 << 20
    static let maxName = 64

    /// The names in the file are those of `aviary-run` (`go/client/place.go`).
    private struct File: Decodable {
        var server, keyFile, relay, caFile, tokenFile, fingerprint, identityFile,
            createdBy: String?
        var api, namespace: String?

        static let names: Set<String> = [
            "server", "key_file", "relay", "ca_file", "token_file", "fingerprint", "identity_file",
            "created_by", "api", "namespace",
        ]

        enum CodingKeys: String, CodingKey {
            case server, relay, fingerprint, api, namespace
            case keyFile = "key_file"
            case caFile = "ca_file"
            case tokenFile = "token_file"
            case identityFile = "identity_file"
            case createdBy = "created_by"
        }
    }

    /// Reads the file at `path` and the files that it names, seen from its folder.
    public static func read(path: String, name: String, id: String) throws(AviaryError)
        -> ReadClusterPlace
    {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= maxName,
            !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else {
            throw refused("The name of a place has 1 to \(maxName) characters on one line.")
        }
        guard path.hasPrefix("/") else { throw refused("The path of the file is not absolute.") }
        let data = try small(path)
        guard let whole = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let file = try? JSONDecoder().decode(File.self, from: data)
        else { throw refused("This is no file of a place.") }
        if let other = whole.keys.filter({ !File.names.contains($0) }).min() {
            throw refused(
                "The file of the place has \"\(shown(other))\", which this version does not know.")
        }
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        func beside(_ name: String?) -> String? {
            guard let name, !name.isEmpty else { return nil }
            return name.hasPrefix("/") ? name : folder.appendingPathComponent(name).path
        }
        func text(_ name: String?) throws(AviaryError) -> String? {
            guard let path = beside(name) else { return nil }
            guard let text = String(data: try small(path), encoding: .utf8) else {
                throw refused("The file \(path) is no text.")
            }
            return text
        }
        for address in [file.server, file.relay, file.api] {
            guard let address, !address.isEmpty else { continue }
            guard let parts = URLComponents(string: address), parts.scheme == "https",
                parts.host?.isEmpty == false, parts.user == nil, parts.query == nil,
                parts.fragment == nil
            else {
                throw refused(
                    "An address of a place begins with https:// and has no more than a host and a path."
                )
            }
        }
        guard (file.server ?? "").isEmpty != (file.relay ?? "").isEmpty else {
            throw refused("The file of a place names one address: server or relay.")
        }
        guard let fingerprint = file.fingerprint, !fingerprint.isEmpty,
            let identity = try text(file.identityFile)
        else {
            throw refused(
                "The file of a place needs fingerprint and identity_file, so that nobody else can stand in for it."
            )
        }
        let key = try text(file.keyFile)
        guard key != nil || file.tokenFile != nil else {
            throw refused("The file of the place has no key_file and no token_file.")
        }
        func given(_ text: String?) -> String? { text?.isEmpty == false ? text : nil }
        return ReadClusterPlace(
            place: ClusterPlace(
                id: id, name: name, server: given(file.server), relay: given(file.relay),
                api: given(file.api), namespace: given(file.namespace), fingerprint: fingerprint,
                identity: identity, ca: try text(file.caFile), createdBy: given(file.createdBy),
                tokenFile: beside(file.tokenFile)), key: key)
    }

    /// The token as its file has it now.
    func token() throws(AviaryError) -> String? {
        guard let tokenFile else { return nil }
        guard let text = String(data: try Self.small(tokenFile), encoding: .utf8) else {
            throw Self.refused("The file of the token is no text.")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func small(_ path: String) throws(AviaryError) -> Data {
        guard let file = FileHandle(forReadingAtPath: path) else {
            throw refused("The file \(path) cannot be read.")
        }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: maxFile + 1), data.count <= maxFile else {
            throw refused("The file \(path) is empty or larger than 1 MiB.")
        }
        return data
    }

    private static func refused(_ message: String) -> AviaryError {
        AviaryError(.invalidState, message: message)
    }

    private static func shown(_ text: String) -> String {
        String(
            text.unicodeScalars.prefix(40).filter {
                $0.isASCII && $0.value >= 32 && $0.value != 127
            }.map(Character.init))
    }
}
