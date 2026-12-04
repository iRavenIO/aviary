import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Images page (plan M6, S8 and S12; ruling G4): the numbers first (base image, project
/// images, free disk), then the base image with the action that builds it and the log of that
/// build, then the project images. The daemon builds the base image beside active runs
/// (ruling K2 of the wave 11 plan of M5).
struct ImagesPage: View {
    let model: AppModel

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Images", subtitle: subtitle)
                .padding(.bottom, Tokens.Spacing.s)
            if let error = model.actionError {
                Text(error)
                    .avStyle("body")
                    .foregroundStyle(Color.av.errorWord)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showsEmptyState {
                emptyState
            } else {
                StatTileRow(tiles)
                baseCard
                if model.isBuilding || !model.buildLog.isEmpty {
                    SectionCard("Build log") {
                        BuildLogView(lines: model.buildLog)
                    }
                }
                projectList
            }
        }
        .pageColumn()
    }

    private var subtitle: String {
        "The Linux images that runs start from. Aviary builds a project image when a run needs one."
    }

    // MARK: Numbers

    private var tiles: [StatTileItem] {
        let base = model.baseImage
        let baseValue = base.map { $0.version > 0 ? "v\($0.version)" : "None" } ?? "None"
        return [
            StatTileItem(
                "Base image", value: baseValue, detail: baseDetail,
                tone: base.map { Color.av.tone(baseTone($0)) }),
            StatTileItem(
                "Base image size",
                value: base?.sizeBytes.map { Formatting.byteSize($0) } ?? "None"),
            StatTileItem("Project images", value: "\(model.projectImages.count)"),
            StatTileItem(
                "Free disk", value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Unknown"
            ),
        ]
    }

    /// The base image's state in the words of ruling K2, else the older status word.
    private var baseDetail: String {
        if let state = model.baseState { return BaseBuildText.words(state) }
        return model.baseImage.map { shownStatus($0).rawValue } ?? "Missing"
    }

    private func baseTone(_ base: ImageSummary) -> PostureTone {
        if let state = model.baseState { return BaseStateLabel.tone(state) }
        return shownStatus(base).tone
    }

    // MARK: Empty state

    /// No base image and no build going or shown: the message of spec 5.22.
    private var showsEmptyState: Bool {
        let missing = model.baseImage == nil || model.baseImage?.status == .missing
        return missing && !model.isBuilding && model.buildLog.isEmpty
            && model.baseBuild == nil && model.baseBuildError == nil
    }

    private var emptyState: some View {
        SectionCard("Base image") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                // Spec 5.22 "Virtual Machines, no base image", with the Aviary name (ADR 0001).
                if let state = model.baseState { BaseStateLabel(state: state) }
                EmptyNote("No Linux base image yet. Aviary needs one to start runs.")
                if model.showsAutoRebuildOff {
                    // Ruling L8: the app starts no base build by itself when the key is off.
                    Text(AppModel.autoRebuildOffText)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
                buildControls(title: "Build Image")
            }
        }
    }

    // MARK: Base image

    private var baseCard: some View {
        SectionCard("Base image") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                if let state = model.baseState {
                    BaseStateLabel(
                        state: state, version: model.baseImage.flatMap { versionText($0.version) })
                } else if let base = model.baseImage {
                    ImageStatusBadge(shownStatus(base), version: versionText(base.version))
                } else {
                    ImageStatusBadge(model.isBuilding ? .building : .missing)
                }
                if let reason = model.automaticBuildReason {
                    Text(BaseBuildText.automatic(reason))
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.showsAutoRebuildOff {
                    // Ruling L8: the app starts no base build by itself when the key is off.
                    Text(AppModel.autoRebuildOffText)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
                if let base = model.baseImage, base.version > 0 { imageTable(base) }
                buildControls(title: baseButtonTitle)
                if let error = model.baseBuildError {
                    Text(error)
                        .avStyle("body")
                        .foregroundStyle(Color.av.errorWord)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let text = lastBuildText {
                    Text(text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                }
            }
        }
    }

    private var baseButtonTitle: String {
        if let base = model.baseImage, base.status != .missing { return "Rebuild Base Image" }
        return "Build Base Image"
    }

    /// The button, with the free disk space beside it (S8). A run may be active (ruling K2).
    /// While a build runs the button is off: the daemon has no cancel call in this client, and
    /// a second request would only join the running build.
    @ViewBuilder private func buildControls(title: String) -> some View {
        HStack(spacing: Tokens.Spacing.m) {
            Button(title) { Task { await model.buildBase() } }
                .buttonStyle(.borderedProminent)
                .tint(Color.av.accent)
                .disabled(model.isBuilding || !model.service.isRunning)
            if let free = model.freeDiskBytes {
                Text("\(Formatting.byteSize(free)) free")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
    }

    private var lastBuildText: String? {
        guard !model.isBuilding, let build = model.baseBuild else { return nil }
        return BaseBuildText.ended(build)
    }

    // MARK: Project images

    private var projectList: some View {
        SectionCard("Project images") {
            if model.projectImages.isEmpty {
                // Spec is silent: the text. Project images are built at run start (S8).
                EmptyNote("Project images appear here after a run builds one.")
            } else {
                VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                    ForEach(Array(model.projectImages.enumerated()), id: \.offset) {
                        index, image in
                        if index > 0 { Divider().overlay(Color.av.separator) }
                        projectEntry(image)
                    }
                }
            }
        }
    }

    private func projectEntry(_ image: ImageSummary) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.s) {
                Text("\(image.projectId ?? "Project") · \(image.agentId)")
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Tokens.Spacing.s)
                ImageStatusBadge(shownStatus(image), version: versionText(image.version))
            }
            imageTable(image)
        }
    }

    // MARK: Shared pieces

    private func imageTable(_ image: ImageSummary) -> some View {
        var rows = [KeyValueRow(key: "Agent", value: image.agentId)]
        rows.append(
            KeyValueRow(
                key: "Size", value: image.sizeBytes.map { Formatting.byteSize($0) } ?? "None"))
        rows.append(
            KeyValueRow(
                key: "Built", value: image.builtAt.map { Formatting.timestamp($0) } ?? "Not built"))
        rows.append(
            KeyValueRow(
                key: "Digest", value: image.digest.map { Formatting.shortDigest($0) } ?? "None",
                monospaced: true))
        return KeyValueTable(rows: rows)
    }

    private func versionText(_ version: Int) -> String? { version > 0 ? "v\(version)" : nil }

    /// The base image shows Building while the app follows its build.
    private func shownStatus(_ image: ImageSummary) -> ImageStatus {
        if image.kind == .base && model.isBuilding { return .building }
        switch image.status {
        case .ready: return .ready
        case .building: return .building
        case .outdated: return .outdated
        case .buildFailed: return .buildFailed
        case .missing: return .missing
        case .inUse: return .inUse
        }
    }
}

/// The base image's state in the words of ruling K2 ("Not built", "Up to date", "Out of date",
/// "Building"), with its version. The Images page and the Dashboard both show it.
struct BaseStateLabel: View {
    let state: BaseImageState
    var version: String?

    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if state == .building {
                // A symbol, not a ProgressView: the render tests cannot draw an AppKit control.
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.av.textSecondary)
            } else {
                Circle()
                    .fill(Color.av.tone(Self.tone(state)))
                    .frame(width: 8, height: 8)
            }
            Text(BaseBuildText.words(state))
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
            if let version {
                Text(version).avStyle("caption").foregroundStyle(Color.av.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Missing is bad, out of date a warning, the rest neutral.
    static func tone(_ state: BaseImageState) -> PostureTone {
        switch state {
        case .missing: return .degraded
        case .outOfDate: return .relaxed
        case .current, .building: return .neutral
        }
    }
}
