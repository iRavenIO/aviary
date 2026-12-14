import AviaryKit
import Foundation
import Observation

// The Container images tab of the Images page (next version plan, K7): the images in the Mac's
// container image cache (av-registry, K3), the cache's size against its limit, Remove, and
// Clear all after a confirm. Every text from the daemon is shown as one plain line.

/// The Mac's container image cache and the actions on it.
@MainActor @Observable public final class ContainerImagesModel {
    /// The images, most recently used first.
    public private(set) var images: [ContainerImage] = []
    /// Every byte of the cache, shared layers counted once.
    public private(set) var totalBytes: Int64 = 0
    /// True once a list has come.
    public private(set) var loaded = false
    /// The last action's failure, as one sentence.
    public private(set) var error: String? {
        didSet { AppLog.showed(error, on: "ContainerImagesModel") }
    }
    /// The last action's success, as one sentence.
    public private(set) var notice: String?
    /// True while Clear all waits for the confirm.
    public private(set) var confirmingClear = false
    /// True while a remove or a clear is sent.
    public private(set) var working = false
    /// The cache's size limit in GiB (`images.containerCacheLimitGiB`).
    public let limitGiB: Int

    @ObservationIgnored private let client: (any ContainerImagesClient)?

    /// Spec is silent: K5 has no call that reads `images.containerCacheLimitGiB`, so the app
    /// shows the default (20 GiB) unless it is given another limit.
    public init(
        client: (any ContainerImagesClient)?,
        limitGiB: Int = GlobalSettingKey.defaultContainerCacheLimitGiB
    ) {
        self.client = client
        self.limitGiB = max(1, limitGiB)
    }

    /// True when the app has a daemon to ask.
    public var hasClient: Bool { client != nil }

    /// The limit in bytes.
    public var limitBytes: Int64 { Int64(limitGiB) * 1_073_741_824 }

    /// The share of the limit in use, from 0 to 1.
    public var usedFraction: Double {
        min(1, max(0, Double(totalBytes) / Double(limitBytes)))
    }

    /// "3.2 GB of 20 GiB", the line beside the bar.
    public var sizeLine: String {
        "\(Formatting.byteSize(totalBytes)) of \(limitGiB) GiB"
    }

    // MARK: Reading

    /// Reads the cache's list.
    public func load() async {
        guard let client else { return }
        do {
            take(try await client.containerImages())
            error = nil
        } catch {
            self.error = GoldenImagesModel.sentence(error)
        }
    }

    // MARK: Actions

    /// Removes one image; a run that needs it pulls it again.
    public func remove(_ image: ContainerImage) async {
        guard let client, !working else { return }
        working = true
        defer { working = false }
        notice = nil
        do {
            take(
                try await client.removeContainerImage(repository: image.repository, tag: image.tag))
            error = nil
            notice = "Removed \(Self.name(image))."
        } catch {
            self.error = GoldenImagesModel.sentence(error)
        }
    }

    /// Asks for the confirm of Clear all.
    public func askClear() {
        guard !images.isEmpty else { return }
        confirmingClear = true
    }

    /// Closes the confirm without clearing.
    public func cancelClear() { confirmingClear = false }

    /// Empties the cache after the confirm. Without the confirm it does nothing.
    public func clearAll() async {
        guard confirmingClear else { return }
        confirmingClear = false
        guard let client, !working else { return }
        working = true
        defer { working = false }
        notice = nil
        do {
            take(try await client.clearContainerImages())
            error = nil
            notice = "The container image cache is empty."
        } catch {
            self.error = GoldenImagesModel.sentence(error)
        }
    }

    // MARK: Text

    /// `repository:tag` as one plain line.
    public nonisolated static func name(_ image: ContainerImage) -> String {
        GoldenImagesModel.plain("\(image.repository):\(image.tag)")
    }

    /// The Clear all confirm's message.
    public var clearMessage: String {
        let count = images.count
        let noun = count == 1 ? "image" : "images"
        return "\(count) \(noun), \(Formatting.byteSize(totalBytes)). A run that needs one "
            + "pulls it again from Docker Hub."
    }

    private func take(_ reply: ContainerImagesReply) {
        images = reply.images.sorted { lhs, rhs in
            lhs.lastUsed != rhs.lastUsed
                ? lhs.lastUsed > rhs.lastUsed : Self.name(lhs) < Self.name(rhs)
        }
        totalBytes = max(0, reply.totalBytes)
        loaded = true
    }

    // MARK: Previews

    /// For render tests: a list with no daemon behind it.
    public func setPreview(_ reply: ContainerImagesReply, error: String? = nil) {
        take(reply)
        self.error = error
    }
}

/// The runs built on a VM image, for the VM images tab (K7).
///
/// Spec is silent: a run's summary names no image, so a base image counts the runs of its
/// agent and a project image the runs of its project and agent.
public enum VMImageRuns {
    /// The runs that `image` serves.
    public static func runs(_ image: ImageSummary, in runs: [RunSummary]) -> [RunSummary] {
        runs.filter { run in
            guard run.agentId == image.agentId else { return false }
            switch image.kind {
            case .base: return true
            case .project: return image.projectId == run.projectId
            }
        }
    }

    /// "None", "1 run" or "3 runs, 1 active".
    public static func text(_ image: ImageSummary, runs all: [RunSummary]) -> String {
        let matched = runs(image, in: all)
        guard !matched.isEmpty else { return "None" }
        let live = matched.filter { [.queued, .starting, .running, .paused].contains($0.state) }
        let head = matched.count == 1 ? "1 run" : "\(matched.count) runs"
        return live.isEmpty ? head : "\(head), \(live.count) active"
    }
}
