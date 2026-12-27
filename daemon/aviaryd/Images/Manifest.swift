import AviaryKit
import Foundation

/// The manifest of one built image version, stored as canonical (RFC 8785)
/// `manifest.json` beside the disk and in the `manifest` column of `images`.
///
/// Lists are kept sorted (packages by name, then architecture, then version; setuid files by
/// path), so the same image always gives the same bytes.
public struct ImageManifest: Sendable, Equatable, Codable {
    /// The file name beside the disk.
    public static let fileName = "manifest.json"

    /// The base image a project image was built on.
    public struct BaseReference: Sendable, Equatable, Codable {
        /// `base_` plus a ULID.
        public var id: String
        public var version: Int
        /// The SHA-256 of the base image's disk.
        public var digest: String

        public init(id: String, version: Int, digest: String) {
            self.id = id
            self.version = version
            self.digest = digest
        }
    }

    /// One installed package, as `dpkg-query` lists it.
    public struct Package: Sendable, Equatable, Codable {
        public var name: String
        public var version: String
        public var architecture: String

        public init(name: String, version: String, architecture: String) {
            self.name = name
            self.version = version
            self.architecture = architecture
        }
    }

    /// The `packages` field: the installed package list and the runtime versions.
    // The shape of `packages`: it holds both parts under their own
    // names; `runtimes` maps a runtime to its version and stays empty in v1 (no typed
    // runtimes).
    public struct Packages: Sendable, Equatable, Codable {
        public var installed: [Package]
        public var runtimes: [String: String]

        public init(installed: [Package], runtimes: [String: String] = [:]) {
            self.installed = installed
            self.runtimes = runtimes
        }
    }

    /// A file with the setuid or setgid bit.
    public struct SetuidFile: Sendable, Equatable, Codable {
        /// The absolute path inside the image.
        public var path: String
        /// The mode with its special bits, as four octal digits (`4755`).
        public var mode: String
        public var setuid: Bool
        public var setgid: Bool

        public init(path: String, mode: String, setuid: Bool, setgid: Bool) {
            self.path = path
            self.mode = mode
            self.setuid = setuid
            self.setgid = setgid
        }
    }

    /// `img_` or `base_` plus a ULID.
    public var id: String
    /// The number within the project and agent (or base definition and agent), from 1.
    public var version: Int
    /// The SHA-256 of the RAW disk.
    public var digest: String
    /// The image key.
    public var imageKey: String
    /// The base image. Nil for a base image.
    // Spec is silent on `base` for a base image, which is built from the OS cloud image and
    // has no base image of its own.
    public var base: BaseReference?
    /// The configuration schema version of the file the build read.
    public var configSchema: Int?
    /// The `configHash` of the project file the build read.
    // Spec is silent on configSchema and configHash for a base image; v1 builds it from the
    // built-in definition, which is no file, so both are absent there.
    public var configHash: String?
    /// When the build sealed the image.
    public var builtAt: EpochMicroseconds
    /// `build_` plus a ULID.
    public var buildId: String
    /// How long the build took.
    public var durationMs: Int64
    /// The guest version (`GuestBinary.version`).
    public var guestVersion: String
    /// The agent's version inside the image.
    public var agentVersion: String
    /// What a base image was built from, without the OS image (`BaseImageBuilder.recipeDigest`).
    /// Nil for a Golden Image and for a base built before this field.
    // Not: the image key alone cannot be compared on a Mac that has
    // no verified OS image on disk.
    public var recipeDigest: String?
    public var packages: Packages
    public var setuid: [SetuidFile]
    /// The blob reference (SHA-256) of the full provisioning log.
    public var log: String

    public init(
        id: String, version: Int, digest: String, imageKey: String, base: BaseReference?,
        configSchema: Int?, configHash: String?, builtAt: EpochMicroseconds, buildId: String,
        durationMs: Int64, guestVersion: String, agentVersion: String, packages: Packages,
        setuid: [SetuidFile], log: String
    ) {
        self.id = id
        self.version = version
        self.digest = digest
        self.imageKey = imageKey
        self.base = base
        self.configSchema = configSchema
        self.configHash = configHash
        self.builtAt = builtAt
        self.buildId = buildId
        self.durationMs = durationMs
        self.guestVersion = guestVersion
        self.agentVersion = agentVersion
        self.packages = packages
        self.setuid = setuid
        self.log = log
        sortLists()
    }

    /// True for a base image (`base_` id).
    public var isBaseImage: Bool { id.hasPrefix(BaseImageIDPrefix.prefix) }

    // MARK: Validation

    /// Throws `internal` naming the first field that breaks the manifest rules: ids with their
    /// prefixes, versions from 1, digests and blob references as SHA-256, a project image with
    /// its base, schema and hash, no negative time.
    public func validate() throws(AviaryError) {
        func fail(_ field: String, _ problem: String) -> AviaryError {
            AviaryError(.internal, message: "The image manifest field \(field) \(problem).")
        }
        if isBaseImage {
            guard BaseImageID(rawValue: id) != nil else { throw fail("id", "is not a base id") }
        } else {
            guard ImageID(rawValue: id) != nil else { throw fail("id", "is not an image id") }
        }
        guard version >= 1 else { throw fail("version", "must be 1 or more") }
        guard ContentHash.isSHA256Hex(digest) else { throw fail("digest", "is not a SHA-256") }
        guard ContentHash.isSHA256Hex(imageKey) else {
            throw fail("imageKey", "is not a SHA-256")
        }
        if let base {
            guard BaseImageID(rawValue: base.id) != nil else {
                throw fail("base.id", "is not a base id")
            }
            guard base.version >= 1 else { throw fail("base.version", "must be 1 or more") }
            guard ContentHash.isSHA256Hex(base.digest) else {
                throw fail("base.digest", "is not a SHA-256")
            }
        } else if !isBaseImage {
            throw fail("base", "is missing for a project image")
        }
        if let configSchema {
            guard configSchema >= 1 else { throw fail("configSchema", "must be 1 or more") }
        } else if !isBaseImage {
            throw fail("configSchema", "is missing for a project image")
        }
        if let configHash {
            guard ContentHash.isSHA256Hex(configHash) else {
                throw fail("configHash", "is not a SHA-256")
            }
        } else if !isBaseImage {
            throw fail("configHash", "is missing for a project image")
        }
        guard builtAt >= 0 else { throw fail("builtAt", "is before 1970") }
        guard buildId.hasPrefix(Self.buildIDPrefix),
            ULID(string: String(buildId.dropFirst(Self.buildIDPrefix.count))) != nil
        else { throw fail("buildId", "is not build_ plus a ULID") }
        guard durationMs >= 0 else { throw fail("durationMs", "is negative") }
        guard !guestVersion.isEmpty else { throw fail("guestVersion", "is empty") }
        guard !agentVersion.isEmpty else { throw fail("agentVersion", "is empty") }
        if let recipeDigest {
            guard isBaseImage else { throw fail("recipeDigest", "belongs to a base image only") }
            guard ContentHash.isSHA256Hex(recipeDigest) else {
                throw fail("recipeDigest", "is not a SHA-256")
            }
        }
        for (index, package) in packages.installed.enumerated() {
            guard !package.name.isEmpty, !package.version.isEmpty else {
                throw fail("packages.installed[\(index)]", "needs a name and a version")
            }
        }
        for (index, file) in setuid.enumerated() {
            guard file.path.hasPrefix("/") else {
                throw fail("setuid[\(index)].path", "is not absolute")
            }
            guard file.mode.utf8.count == 4,
                file.mode.utf8.allSatisfy({ (0x30...0x37).contains($0) })
            else { throw fail("setuid[\(index)].mode", "is not four octal digits") }
            guard file.setuid || file.setgid else {
                throw fail("setuid[\(index)]", "has neither setuid nor setgid")
            }
        }
        guard ContentHash.isSHA256Hex(log) else { throw fail("log", "is not a SHA-256") }
    }

    /// The prefix of a build id.
    public static let buildIDPrefix = "build_"

    // MARK: JSON

    /// The manifest as JSON.
    public func jsonValue() throws(AviaryError) -> JSONValue {
        try CanonicalJSON.jsonValue(of: self)
    }

    /// The canonical bytes of `manifest.json`. Validates first.
    public func canonicalJSON() throws(AviaryError) -> Data {
        try validate()
        return try CanonicalJSON.encode(jsonValue())
    }

    /// The manifest in `data`. Refuses (`internal`) JSON that is not a manifest object, an
    /// unknown or missing field, a null, a value of the wrong type, and a manifest that fails
    /// `validate()`. Lists are sorted after reading.
    public static func decode(_ data: Data) throws(AviaryError) -> ImageManifest {
        let read: ImageManifest
        let given: JSONValue
        do {
            read = try JSONDecoder().decode(ImageManifest.self, from: data)
            given = try JSONDecoder().decode(JSONValueReader.self, from: data).value
        } catch {
            throw AviaryError(.internal, message: "The image manifest cannot be read: \(error)")
        }
        // Writing back what was read must give what was given: anything else is a field this
        // type does not know, or a null.
        guard try read.jsonValue() == given else {
            throw AviaryError(
                .internal,
                message: "The image manifest holds a field that is not part of its format.")
        }
        var sorted = read
        sorted.sortLists()
        try sorted.validate()
        return sorted
    }

    // MARK: Files

    /// Writes `manifest.json` into `folder` and returns its URL. The seal
    /// makes it read-only afterwards.
    @discardableResult
    public func write(toFolder folder: URL) throws(AviaryError) -> URL {
        let url = folder.appendingPathComponent(Self.fileName)
        let data = try canonicalJSON()
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw AviaryError(.internal, message: "Cannot write \(url.path): \(error)")
        }
        return url
    }

    /// Reads `manifest.json` from `folder`. Throws `notFound` when there is none.
    public static func read(fromFolder folder: URL) throws(AviaryError) -> ImageManifest {
        let url = folder.appendingPathComponent(fileName)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AviaryError(.notFound, message: "Cannot read \(url.path): \(error)")
        }
        return try decode(data)
    }

    private mutating func sortLists() {
        packages.installed.sort { a, b in
            (a.name, a.architecture, a.version) < (b.name, b.architecture, b.version)
        }
        setuid.sort { $0.path < $1.path }
    }
}

/// Reads any JSON into a `JSONValue`, to compare a manifest file with what was decoded.
struct JSONValueReader: Decodable {
    let value: JSONValue

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            value = .null
        } else if let flag = try? container.decode(Bool.self) {
            value = .bool(flag)
        } else if let number = try? container.decode(Double.self) {
            value = .number(number)
        } else if let text = try? container.decode(String.self) {
            value = .string(text)
        } else if let items = try? container.decode([JSONValueReader].self) {
            value = .array(items.map(\.value))
        } else {
            let members = try container.decode([String: JSONValueReader].self)
            value = .object(members.mapValues(\.value))
        }
    }
}
