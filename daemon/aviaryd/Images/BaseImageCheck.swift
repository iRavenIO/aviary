import AviaryKit
import AviaryStorage
import Darwin
import Foundation

// The daemon says whether a base image is missing, current,
// out of date or building, and a run start builds a base that is missing or out of date.

/// What the daemon would build now for one base line: the key of the current definition, guest
/// binary and agent version, and the two versions a manifest records.
public struct BaseExpectation: Sendable, Equatable {
    public var agentId: String
    public var baseDefinition: String
    /// The image key a base build would record now (`BaseImageBuilder.baseImageKey`). Nil when
    /// it cannot be computed without a download: no verified OS image is in `downloads/`.
    public var key: String?
    /// The agent's pinned version in its definition.
    public var agentVersion: String
    /// The guest version of the guest binary in the app (`GuestBinary.version`).
    public var guestVersion: String
    /// The key's parts without the OS image (`BaseImageBuilder.recipeDigest`). Nil when a file
    /// of the app is missing.
    public var recipeDigest: String?

    public init(
        agentId: String, baseDefinition: String, key: String?, agentVersion: String,
        guestVersion: String, recipeDigest: String? = nil
    ) {
        self.recipeDigest = recipeDigest
        self.agentId = agentId
        self.baseDefinition = baseDefinition
        self.key = key
        self.agentVersion = agentVersion
        self.guestVersion = guestVersion
    }

    /// The line of images this expectation is for.
    public var line: ImageLine {
        .base(baseDefinition: baseDefinition, agentId: agentId, guest: .linux)
    }
}

/// What a run start must do about the base before it chooses its image.
public enum BaseNeed: Sendable, Equatable {
    /// The base is usable as it is.
    case none
    /// No usable version exists: build it and wait, whatever `images.autoRebuild` says.
    case missing
    /// The current version is out of date and `images.autoRebuild` is on: build and wait.
    case outOfDate
}

/// The base image's state, as pure functions over its rows.
public enum BaseImageCheck {
    /// The current version of a base line that a run can boot from: current, Ready, not being
    /// deleted, and its disk in place (`hasDisk`).
    public static func usable(_ versions: [Image], hasDisk: (Image) -> Bool) -> Image? {
        versions.first { $0.current && $0.state == .ready && hasDisk($0) }
    }

    /// True when `image` was built from another definition, guest binary or agent version than
    /// `expected`.
    ///
    /// With a key, the recorded key is compared. Without one (no verified OS image on disk, so
    /// the key's OS image part is unknown), the manifest's recipe digest is compared, which covers
    /// every other part. A base from before that field has none: its agent version and the
    /// SHA-256 part of its guest version are compared instead.
    // How to judge a base without its full key. The manifest records the agent
    // version and the guest version (`<app version>+<12 hex digits of the SHA-256>`); only the
    // hex part is compared, because the key holds the binary's digest, not the app version. A
    // version with no manifest cannot be judged and counts as current. So does a base with no
    // recipe digest when both versions agree: with no OS image on disk the Mac may have no
    // network either, and a missing field proves nothing about the image.
    public static func isOutOfDate(_ image: Image, expected: BaseExpectation) -> Bool {
        if let key = expected.key { return image.imageKey != key }
        guard case .object(let manifest) = image.manifest else { return false }
        if case .string(let recorded) = manifest["recipeDigest"], let wanted = expected.recipeDigest
        {
            return recorded != wanted
        }
        if case .string(let agent) = manifest["agentVersion"], agent != expected.agentVersion {
            return true
        }
        // A guest version without `+` (an older format) cannot be judged.
        if case .string(let guest) = manifest["guestVersion"],
            let recorded = guestDigest(guest), let wanted = guestDigest(expected.guestVersion),
            recorded != wanted
        {
            return true
        }
        return false
    }

    /// The part of a guest version after `+`: the first hex digits of the binary's SHA-256.
    static func guestDigest(_ version: String) -> Substring? {
        guard let plus = version.lastIndex(of: "+") else { return nil }
        return version[version.index(after: plus)...]
    }

    /// The state the image list shows. A build that is queued or running wins; then a line
    /// with no usable version is missing; then the key decides.
    public static func state(
        versions: [Image], builds: [ImageBuild], expected: BaseExpectation,
        hasDisk: (Image) -> Bool
    ) -> BaseImageState {
        if builds.contains(where: { $0.state == .queued || $0.state == .running }) {
            return .building
        }
        guard let current = usable(versions, hasDisk: hasDisk) else { return .missing }
        return isOutOfDate(current, expected: expected) ? .outOfDate : .current
    }

    /// What a run start must do. A missing base is built whatever `autoRebuild` says; an out of
    /// date one only when it is on, else the run uses it as it is.
    public static func need(
        versions: [Image], expected: BaseExpectation?, autoRebuild: Bool,
        hasDisk: (Image) -> Bool
    ) -> BaseNeed {
        guard let current = usable(versions, hasDisk: hasDisk) else { return .missing }
        guard autoRebuild, let expected, isOutOfDate(current, expected: expected) else {
            return .none
        }
        return .outOfDate
    }
}

extension BaseImageBuilder {
    /// The verified OS image that `avx-imagebuilder fetch` left in `downloads/<os-image>/`, read
    /// from its marker. Nil when there is none or it cannot be read. Nothing is downloaded.
    public func verifiedDownload() -> OSImageDownload? {
        let marker = downloadFolder.appendingPathComponent(Self.verifiedMarkerName)
        guard let data = try? LiveImageFileRead.regularFile(marker, limit: 64 << 10) else {
            return nil
        }
        return try? JSONDecoder().decode(OSImageDownload.self, from: data)
    }

    /// The marker file of a verified download (`fetch.MarkerName` of the image builder).
    public static let verifiedMarkerName = "verified.json"

    /// What a base build of `agent` would record now. The key is computed as the build does,
    /// from the verified OS image on disk; nil when there is none or a file of the app is
    /// missing.
    public func expectation(agent: AgentDefinition, baseDefinition: String) -> BaseExpectation {
        let request = BaseBuildRequest(agent: agent, baseDefinition: baseDefinition)
        let key = verifiedDownload().flatMap { try? baseImageKey(request, download: $0) }
        return BaseExpectation(
            agentId: agent.id, baseDefinition: baseDefinition, key: key,
            agentVersion: agent.install.version, guestVersion: guest.version,
            recipeDigest: try? recipeDigest(request))
    }
}

/// Reads a small regular file without following a link.
enum LiveImageFileRead {
    static func regularFile(_ url: URL, limit: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit
        else { throw CocoaError(.fileReadUnknown) }
        return try handle.readToEnd() ?? Data()
    }
}
