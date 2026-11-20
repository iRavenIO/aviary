import AviaryConfig
import AviaryKit
import CryptoKit
import Foundation

/// The image section of a project with every default applied (ruling R8): the values the
/// image key of spec 8.4 step 1 covers, in one fixed form.
///
/// Two image sections that differ only in how a value is written give the same value here:
/// a key left out and the same key set to its default, `100GB` and `102400 MB`, a step with no
/// timeout and the same step with `30m`, an empty list and no list. Order inside lists is kept,
/// because steps, packages and verify commands run in the order written.
public struct EffectiveImage: Sendable, Equatable {
    /// One entry of `image.steps`.
    public struct Step: Sendable, Equatable {
        public var name: String
        public var run: String
        /// The step's timeout in seconds; the default is `StepFormat.defaultTimeoutSeconds`.
        public var timeoutSeconds: Int

        public init(name: String, run: String, timeoutSeconds: Int) {
            self.name = name
            self.run = run
            self.timeoutSeconds = timeoutSeconds
        }
    }

    /// `image.os`, default `linux`.
    public var os: ConfigGuestOS
    /// `image.distro`: `ubuntu-24.04` for Linux, nil for macOS.
    public var distro: String?
    /// `image.arch`: `arm64`, the only VM architecture.
    public var arch: String
    /// `image.base`: `ubuntu-24.04` for Linux. Nil for macOS, whose default base has no name
    /// in v1.
    public var base: String?
    /// `image.disk` in bytes, default 100 GB.
    public var diskBytes: Int64
    /// `image.rosetta`, default false.
    public var rosetta: Bool
    /// `image.packages.apt`, in the order written.
    public var aptPackages: [String]
    /// `image.packages.brew`, in the order written. Refused in v1 (macOS guest).
    public var brewPackages: [String]
    /// `image.runtimes`. Refused in v1.
    public var runtimes: [String: String]
    /// `image.tools`. Refused in v1.
    public var tools: [ConfigImage.ToolsItem]
    /// `image.users`. Refused in v1.
    public var users: [ConfigImage.UsersItem]
    /// `image.env`. Refused in v1.
    public var env: [String: String]
    /// `image.files`. Refused in v1.
    public var files: [ConfigImage.FilesItem]
    /// `image.steps`, in order.
    public var steps: [Step]
    /// `image.verify`, in order.
    public var verify: [String]
    /// `image.build.network.mode`, default `allowlist`.
    public var buildNetworkMode: ConfigNetworkMode
    /// `image.build.network.allow`, in the order written.
    public var buildNetworkAllow: [ConfigRule]

    /// The default of `image.base` and `image.distro` on Linux (spec 13.4).
    public static let linuxBase = "ubuntu-24.04"
    /// The default of `image.disk` (spec 13.4).
    public static let defaultDisk = "100GB"

    /// The image section of `config` with defaults applied.
    public init(_ config: EffectiveConfig) throws(AviaryError) {
        try self.init(config.image)
    }

    /// `image` with defaults applied. Throws `configInvalid` for a size or duration that the
    /// schema should have refused, or a disk too large to count in bytes.
    public init(_ image: ConfigImage) throws(AviaryError) {
        let os = image.os ?? .linux
        self.os = os
        // Spec is silent on the defaults of image.distro, image.arch and image.base: 13.4 gives
        // one value for distro and arch, and names ubuntu-24.04 as the base for Linux. Those are
        // taken as the defaults, so writing them changes nothing (R8).
        switch os {
        case .linux:
            self.distro = image.distro?.rawValue ?? Self.linuxBase
            self.base = image.base ?? Self.linuxBase
        case .macos:
            self.distro = image.distro?.rawValue
            self.base = image.base
        }
        self.arch = image.arch?.rawValue ?? ConfigImage.Arch.arm64.rawValue
        self.diskBytes = try Self.sizeBytes(image.disk ?? Self.defaultDisk, key: "image.disk")
        self.rosetta = image.rosetta ?? false
        self.aptPackages = image.packages?.apt ?? []
        self.brewPackages = image.packages?.brew ?? []
        self.runtimes = image.runtimes ?? [:]
        self.tools = image.tools ?? []
        self.users = image.users ?? []
        self.env = image.env ?? [:]
        self.files = image.files ?? []
        var steps: [Step] = []
        for (index, item) in (image.steps ?? []).enumerated() {
            guard let name = item.name, let run = item.run else {
                throw AviaryError(
                    .configInvalid,
                    message: "image.steps[\(index)] needs both name and run (spec 13.4).")
            }
            let timeout = try StepFormat.timeoutSeconds(
                item.timeout, key: "image.steps[\(index)].timeout")
            steps.append(Step(name: name, run: run, timeoutSeconds: timeout))
        }
        self.steps = steps
        self.verify = image.verify ?? []
        self.buildNetworkMode = image.build?.network?.mode ?? .allowlist
        self.buildNetworkAllow = image.build?.network?.allow ?? []
    }

    /// The values as JSON, in the form the image key hashes.
    ///
    /// Empty lists and maps are left out, so an empty list and no list give the same key.
    // Spec is silent on whether an empty list equals an absent one; both build the same image,
    // so they give the same key. Entries of image.tools, image.users, image.files and
    // image.build.network.allow are kept as written, without their own defaults applied: the
    // first three are refused in v1, and build rules are decided with the build network in M3.
    public func jsonValue() throws(AviaryError) -> JSONValue {
        var out: [String: JSONValue] = [
            "os": .string(os.rawValue),
            "arch": .string(arch),
            "rosetta": .bool(rosetta),
            "build": .object(["network": .object(try buildNetwork())]),
        ]
        guard let disk = JSONValue(exactly: diskBytes) else {
            throw AviaryError(.configInvalid, message: "image.disk is too large.")
        }
        out["diskBytes"] = disk
        if let distro { out["distro"] = .string(distro) }
        if let base { out["base"] = .string(base) }
        var packages: [String: JSONValue] = [:]
        if !aptPackages.isEmpty { packages["apt"] = .array(aptPackages.map { .string($0) }) }
        if !brewPackages.isEmpty { packages["brew"] = .array(brewPackages.map { .string($0) }) }
        if !packages.isEmpty { out["packages"] = .object(packages) }
        if !runtimes.isEmpty { out["runtimes"] = .object(runtimes.mapValues { .string($0) }) }
        if !tools.isEmpty { out["tools"] = try CanonicalJSON.jsonValue(of: tools) }
        if !users.isEmpty { out["users"] = try CanonicalJSON.jsonValue(of: users) }
        if !env.isEmpty { out["env"] = .object(env.mapValues { .string($0) }) }
        if !files.isEmpty { out["files"] = try CanonicalJSON.jsonValue(of: files) }
        if !steps.isEmpty {
            out["steps"] = .array(
                steps.map { step in
                    .object([
                        "name": .string(step.name),
                        "run": .string(step.run),
                        "timeoutSeconds": .number(Double(step.timeoutSeconds)),
                    ])
                })
        }
        if !verify.isEmpty { out["verify"] = .array(verify.map { .string($0) }) }
        return .object(out)
    }

    private func buildNetwork() throws(AviaryError) -> [String: JSONValue] {
        var out: [String: JSONValue] = ["mode": .string(buildNetworkMode.rawValue)]
        if !buildNetworkAllow.isEmpty {
            out["allow"] = try CanonicalJSON.jsonValue(of: buildNetworkAllow)
        }
        return out
    }

    /// The bytes of a configuration size (`16GB`, `20 MB`; binary units, schema `size`).
    public static func sizeBytes(_ text: String, key: String) throws(AviaryError) -> Int64 {
        var digits = Substring(text)
        let unit: Int64
        if digits.hasSuffix("GB") {
            unit = 1 << 30
        } else if digits.hasSuffix("MB") {
            unit = 1 << 20
        } else {
            throw invalidSize(text, key: key)
        }
        digits = digits.dropLast(2)
        if digits.hasSuffix(" ") { digits = digits.dropLast() }
        guard let count = Int64(digits), count > 0, String(count) == digits else {
            throw invalidSize(text, key: key)
        }
        let (bytes, overflow) = count.multipliedReportingOverflow(by: unit)
        // RFC 8785 numbers are doubles: a size must stay exact in one.
        guard !overflow, bytes <= 1 << 53 else {
            throw AviaryError(.configInvalid, message: "\(key) \"\(text)\" is too large.")
        }
        return bytes
    }

    private static func invalidSize(_ text: String, key: String) -> AviaryError {
        AviaryError(
            .configInvalid,
            message: "\(key) \"\(text)\" is not a size; write a whole number and MB or GB.")
    }
}

/// The guest binary bundled with the app (question Q12 of the M1 plan).
///
/// Its version is the app version plus the first 12 hex digits of the binary's SHA-256; the
/// image key uses the full digest. The host computes the digest from the bundled file, since a
/// binary cannot carry its own digest.
public struct GuestBinary: Sendable, Equatable {
    /// The app version stamped into the guest at build time.
    public let appVersion: String
    /// The SHA-256 of the binary, 64 lowercase hex characters.
    public let sha256: String

    /// Throws `internal` when `sha256` is not 64 lowercase hex characters or the app version is
    /// empty.
    public init(appVersion: String, sha256: String) throws(AviaryError) {
        guard !appVersion.isEmpty else {
            throw AviaryError(.internal, message: "The guest binary needs an app version.")
        }
        guard ContentHash.isSHA256Hex(sha256) else {
            throw AviaryError(
                .internal, message: "The guest binary digest \"\(sha256)\" is not a SHA-256.")
        }
        self.appVersion = appVersion
        self.sha256 = sha256
    }

    /// The binary at `url`, read in pieces so a large file is never held whole.
    public static func read(at url: URL, appVersion: String) throws(AviaryError) -> GuestBinary {
        try GuestBinary(appVersion: appVersion, sha256: sha256OfFile(at: url))
    }

    /// The guest version of spec 8.6 (`guestVersion`): `<app version>+<12 hex digits>`.
    // Spec is silent on how the two parts are joined; `+` is the build-metadata mark of
    // semantic versioning, so the app version keeps its own meaning.
    public var version: String { appVersion + "+" + sha256.prefix(12) }

    /// The SHA-256 of the file at `url`, as lowercase hex. Throws `notFound` when it cannot be
    /// read.
    public static func sha256OfFile(at url: URL) throws(AviaryError) -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw AviaryError(.notFound, message: "Cannot read \(url.path): \(error)")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            throw AviaryError(.notFound, message: "Cannot read \(url.path): \(error)")
        }
        let digest = hasher.finalize()
        return digest.map { byte in
            let text = String(byte, radix: 16)
            return byte < 16 ? "0" + text : text
        }.joined()
    }
}

/// The image key of spec 8.4 step 1: the SHA-256 over the canonical JSON (RFC 8785) of the
/// image-affecting values of 8.5 with defaults applied (R8), the base image digest, the guest
/// binary's full SHA-256 (Q12) and the build-step format version.
///
/// The key reads only the `image` section. Run settings, Global settings, credentials and the
/// project's files never reach it (spec 8.5, the "No" rows).
public enum ImageKey {
    /// What the key covers.
    public struct Inputs: Sendable, Equatable {
        public var image: EffectiveImage
        /// The SHA-256 of the base image's disk, 64 lowercase hex characters.
        public var baseImageDigest: String
        /// The SHA-256 of the guest binary, 64 lowercase hex characters.
        public var guestBinarySHA256: String
        /// The build-step format version.
        public var stepFormatVersion: Int

        public init(
            image: EffectiveImage, baseImageDigest: String, guestBinarySHA256: String,
            stepFormatVersion: Int = StepFormat.version
        ) {
            self.image = image
            self.baseImageDigest = baseImageDigest
            self.guestBinarySHA256 = guestBinarySHA256
            self.stepFormatVersion = stepFormatVersion
        }
    }

    /// The document the key hashes:
    ///
    ///     {"baseImageDigest": "...", "guestBinarySHA256": "...", "image": {...},
    ///      "stepFormatVersion": 1}
    ///
    /// Throws `internal` when a digest is not 64 lowercase hex characters.
    public static func document(_ inputs: Inputs) throws(AviaryError) -> JSONValue {
        guard ContentHash.isSHA256Hex(inputs.baseImageDigest) else {
            throw AviaryError(
                .internal,
                message: "The base image digest \"\(inputs.baseImageDigest)\" is not a SHA-256.")
        }
        guard ContentHash.isSHA256Hex(inputs.guestBinarySHA256) else {
            throw AviaryError(
                .internal,
                message:
                    "The guest binary digest \"\(inputs.guestBinarySHA256)\" is not a SHA-256.")
        }
        guard inputs.stepFormatVersion >= 1 else {
            throw AviaryError(
                .internal, message: "Step format version \(inputs.stepFormatVersion) is not valid.")
        }
        return .object([
            "baseImageDigest": .string(inputs.baseImageDigest),
            "guestBinarySHA256": .string(inputs.guestBinarySHA256),
            "image": try inputs.image.jsonValue(),
            "stepFormatVersion": .number(Double(inputs.stepFormatVersion)),
        ])
    }

    /// The key: 64 lowercase hex characters.
    public static func compute(_ inputs: Inputs) throws(AviaryError) -> String {
        try CanonicalJSON.hash(document(inputs))
    }

    /// The key of the image section of `config`.
    public static func compute(
        config: EffectiveConfig, baseImageDigest: String, guest: GuestBinary,
        stepFormatVersion: Int = StepFormat.version
    ) throws(AviaryError) -> String {
        try compute(
            Inputs(
                image: EffectiveImage(config), baseImageDigest: baseImageDigest,
                guestBinarySHA256: guest.sha256, stepFormatVersion: stepFormatVersion))
    }
}
