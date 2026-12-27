import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Container images tab of the Images page: the cache's size against
/// its limit, then one card per image with repository, tag, size and last use, and Remove. Clear
/// all asks first.
struct ContainerImagesTab: View {
    @Environment(\.closedKeys) private var closed
    @Environment(\.serviceReachable) private var serviceReachable
    let model: AppModel
    let images: ContainerImagesModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            if let lock = closed.off(.containers) {
                ClosedValue(lock.value, note: lock.by)
            }
            cacheCard
            imageList
        }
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
                    Text(images.images.count == 1 ? "1 image" : "\(images.images.count) images")
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize()
                    CacheBar(fraction: images.usedFraction)
                    Text(images.sizeLine)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize()
                }
                HStack(spacing: Tokens.Spacing.m) {
                    if closed.off(.containers) == nil {
                        Button("Clear All…") { images.askClear() }
                            .buttonStyle(.destructivePill)
                            .disabled(!enabled || images.images.isEmpty)
                            .help(model.serviceAwayReason ?? "Remove every image from the cache.")
                    }
                    Spacer(minLength: 0)
                    Text(
                        "Free disk: "
                            + (model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Not known")
                    )
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                }
                if serviceReachable, let error = images.error {
                    ResultLine(
                        text: error, tone: .failure, kept: "Runs keep the images they have.")
                } else if let notice = images.notice {
                    ResultLine(text: notice, tone: .success)
                }
            }
        }
    }

    // MARK: Images

    private var isLoading: Bool { !images.loaded && images.hasClient && serviceReachable }

    @ViewBuilder private var imageList: some View {
        if images.images.isEmpty, !isLoading {
            EmptyStateView(
                symbol: Tokens.Icons.Thing.containers.symbol, title: "No container images yet",
                message: "Container images appear here after a run pulls one from Docker Hub."
            )
            .fillsPage()
        } else {
            imageCard
        }
    }

    private var imageCard: some View {
        SectionCard("Images") {
            if isLoading {
                ContentShape(sentence: "Reading the container images.") {
                    KeyValueTable(rows: [
                        KeyValueRow(key: "Repository", value: "docker.io/library/image"),
                        KeyValueRow(key: "Tag", value: "latest"),
                        KeyValueRow(key: "Size", value: "100 MB"),
                    ])
                }
            } else {
                VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                    ForEach(Array(images.images.enumerated()), id: \.offset) { index, image in
                        if index > 0 { ListRowLine() }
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
                if closed.off(.containers) == nil {
                    Button("Remove") { Task { await images.remove(image) } }
                        .buttonStyle(.secondaryPill)
                        .fixedSize()
                        .disabled(!enabled)
                        .help(
                            model.serviceAwayReason
                                ?? "Remove this image. A run that needs it pulls it again.")
                }
            }
            KeyValueTable(rows: [
                KeyValueRow(key: "Repository", value: GoldenImagesModel.plain(image.repository)),
                KeyValueRow(key: "Tag", value: GoldenImagesModel.plain(image.tag)),
                KeyValueRow(key: "Size", value: Formatting.byteSize(image.sizeBytes)),
                KeyValueRow(
                    key: "Last used",
                    value: image.lastUsed > 0 ? Formatting.timestamp(image.lastUsed) : "Never"),
                // The cache's list names no run, so no run is shown.
                KeyValueRow(
                    key: "Digest", value: Formatting.shortDigest(image.digest), monospaced: true),
            ])
        }
    }
}

/// The cache's size against its limit. A drawn bar, not a ProgressView: the render tests cannot
/// draw an AppKit control.
private struct CacheBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.av.quietHover)
                Capsule()
                    .fill(Color.av.usage(fraction))
                    .frame(width: max(0, proxy.size.width * fraction))
            }
        }
        .frame(height: 8)
        .accessibilityElement()
        .accessibilityLabel("Cache use")
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
    }
}
