import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Container images tab of the Images page (next version plan, K7): the cache's size against
/// its limit, then one card per image with repository, tag, size and last use, and Remove. Clear
/// all asks first.
struct ContainerImagesTab: View {
    @Environment(\.serviceReachable) private var serviceReachable
    let model: AppModel
    let images: ContainerImagesModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            StatTileRow(tiles)
            cacheCard
            imageList
        }
    }

    // MARK: Numbers

    private var tiles: [StatTileItem] {
        [
            StatTileItem(
                "Container images", value: "\(images.images.count)",
                symbol: "shippingbox.circle", tint: .indigo),
            StatTileItem(
                "Cache size", value: Formatting.byteSize(images.totalBytes),
                detail: "of \(images.limitGiB) GiB", symbol: "scalemass", tint: .sky),
            StatTileItem(
                "Free disk",
                value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Unknown",
                symbol: "internaldrive", tint: .slate),
        ]
    }

    // MARK: Cache

    private var enabled: Bool { model.service.isRunning && images.hasClient && !images.working }

    private var cacheCard: some View {
        SectionCard("Image cache") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                Text(
                    "Images that runs pulled from Docker Hub, kept on this Mac so the next run "
                        + "does not download them again. Past the limit the least recently used "
                        + "go first."
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Tokens.Spacing.m) {
                    CacheBar(fraction: images.usedFraction)
                    Text(images.sizeLine)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize()
                }
                HStack(spacing: Tokens.Spacing.m) {
                    Button("Clear All…") { images.askClear() }
                        .buttonStyle(.destructivePill)
                        .disabled(!enabled || images.images.isEmpty)
                        .help(model.serviceAwayReason ?? "Remove every image from the cache.")
                    Spacer(minLength: 0)
                }
                if serviceReachable, let error = images.error {
                    ResultLine(text: error, tone: .failure)
                } else if let notice = images.notice {
                    ResultLine(text: notice, tone: .success)
                }
            }
        }
    }

    // MARK: Images

    private var imageList: some View {
        SectionCard("Images") {
            if images.images.isEmpty {
                EmptyNote("Container images appear here after a run pulls one from Docker Hub.")
            } else {
                VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                    ForEach(Array(images.images.enumerated()), id: \.offset) { _, image in
                        entry(image)
                    }
                }
            }
        }
    }

    private func entry(_ image: ContainerImage) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: ContainerImagesModel.name(image))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(ContainerImagesModel.name(image))
                Spacer(minLength: Tokens.Spacing.s)
                Button("Remove") { Task { await images.remove(image) } }
                    .buttonStyle(.secondaryPill)
                    .fixedSize()
                    .disabled(!enabled)
                    .help(
                        model.serviceAwayReason
                            ?? "Remove this image. A run that needs it pulls it again.")
            }
            KeyValueTable(rows: [
                KeyValueRow(key: "Repository", value: GoldenImagesModel.plain(image.repository)),
                KeyValueRow(key: "Tag", value: GoldenImagesModel.plain(image.tag)),
                KeyValueRow(key: "Size", value: Formatting.byteSize(image.sizeBytes)),
                KeyValueRow(
                    key: "Last used",
                    value: image.lastUsed > 0 ? Formatting.timestamp(image.lastUsed) : "Never"),
                // Spec is silent: the cache's list (K5) names no run, so no run is shown.
                KeyValueRow(
                    key: "Digest", value: Formatting.shortDigest(image.digest), monospaced: true),
            ])
        }
        .rowCardFrame(interactive: false)
        .background(
            Color.av.bgRaised,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
    }
}

/// The cache's size against its limit. A drawn bar, not a ProgressView: the render tests cannot
/// draw an AppKit control.
private struct CacheBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.av.bgRaised)
                Capsule()
                    .fill(fraction >= 0.9 ? Color.av.degraded : Color.av.accent)
                    .frame(width: max(0, proxy.size.width * fraction))
            }
        }
        .frame(height: 8)
        .accessibilityElement()
        .accessibilityLabel("Cache use")
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
    }
}
