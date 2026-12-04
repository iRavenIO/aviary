import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Images page (plan M6, S8 and S12; ruling G4): the numbers first (base image, project
/// images, free disk), then the base image with the action that builds it and the log of that
/// build, then the project images.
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
                "Base image", value: baseValue,
                detail: base.map { shownStatus($0).rawValue } ?? "Missing",
                tone: base.map { Color.av.tone(shownStatus($0).tone) }),
            StatTileItem(
                "Base image size",
                value: base?.sizeBytes.map { Formatting.byteSize($0) } ?? "None"),
            StatTileItem("Project images", value: "\(model.projectImages.count)"),
            StatTileItem(
                "Free disk", value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Unknown"
            ),
        ]
    }

    // MARK: Empty state

    /// No base image and no build going or shown: the message of spec 5.22.
    private var showsEmptyState: Bool {
        let missing = model.baseImage == nil || model.baseImage?.status == .missing
        return missing && !model.isBuilding && model.buildLog.isEmpty
            && model.lastBuild == nil
    }

    private var emptyState: some View {
        SectionCard("Base image") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                // Spec 5.22 "Virtual Machines, no base image", with the Aviary name (ADR 0001).
                EmptyNote("No Linux base image yet. Aviary needs one to start runs.")
                buildControls(title: "Build Image")
            }
        }
    }

    // MARK: Base image

    private var baseCard: some View {
        SectionCard("Base image") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                if let base = model.baseImage {
                    ImageStatusBadge(shownStatus(base), version: versionText(base.version))
                    imageTable(base)
                } else {
                    ImageStatusBadge(model.isBuilding ? .building : .missing)
                }
                buildControls(title: baseButtonTitle)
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

    /// The button (or Cancel while a build runs), with the free disk space beside it (S8).
    @ViewBuilder private func buildControls(title: String) -> some View {
        HStack(spacing: Tokens.Spacing.m) {
            if model.isBuilding {
                Button("Cancel") { Task { await model.cancelBuild() } }
            } else {
                Button(title) { Task { await model.buildBase() } }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.av.accent)
                    .disabled(!model.activeRuns.isEmpty)
            }
            if let free = model.freeDiskBytes {
                Text("\(Formatting.byteSize(free)) free")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
            if !model.activeRuns.isEmpty && !model.isBuilding {
                Text("A run is active. Stop it before building.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var lastBuildText: String? {
        guard !model.isBuilding, let outcome = model.lastBuild else { return nil }
        if let error = outcome.daemonError {
            return "The background service did not start again: \(error)"
        }
        if outcome.cancelled { return "The last build was cancelled." }
        if outcome.exitStatus == 0 { return "The last build finished." }
        return "The last build failed with exit status \(outcome.exitStatus)."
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

    /// The base image shows Building while this app's build child runs.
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
