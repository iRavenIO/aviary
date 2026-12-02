import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Images page (plan M6, S8 and S12): the base image and the project images, with the
/// action that builds the base image and the log of that build.
struct ImagesPage: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            PageHeader(title: "Images")
            if let error = model.actionError {
                Text(error)
                    .avStyle("body")
                    .foregroundStyle(Color.av.errorWord)
                    .textSelection(.enabled)
            }
            if showsEmptyState {
                emptyState
            } else {
                baseCard
                if model.isBuilding || !model.buildLog.isEmpty {
                    BuildLogView(lines: model.buildLog)
                }
                projectList
            }
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
    }

    // MARK: Empty state

    /// No base image and no build going or shown: the message of spec 5.22.
    private var showsEmptyState: Bool {
        let missing = model.baseImage == nil || model.baseImage?.status == .missing
        return missing && !model.isBuilding && model.buildLog.isEmpty
            && model.lastBuild == nil
    }

    private var emptyState: some View {
        VStack(spacing: Tokens.Spacing.l) {
            // Spec 5.22 "Virtual Machines, no base image", with the Aviary name (ADR 0001).
            Text("No Linux base image yet. Aviary needs one to start runs.")
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .multilineTextAlignment(.center)
            buildControls(title: "Build Image")
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Base image

    private var baseCard: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            Text("Base image").avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
            if let base = model.baseImage {
                ImageStatusBadge(
                    shownStatus(base), version: versionText(base.version))
                imageTable(base)
            } else {
                ImageStatusBadge(model.isBuilding ? .building : .missing)
            }
            buildControls(title: baseButtonTitle)
            if let text = lastBuildText {
                Text(text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Tokens.Spacing.l)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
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

    @ViewBuilder private var projectList: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            Text("Project images").avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
            if model.projectImages.isEmpty {
                // Spec is silent: the text. Project images are built at run start (S8).
                Text("Project images appear here after a run builds one.")
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
            } else {
                ForEach(Array(model.projectImages.enumerated()), id: \.offset) { _, image in
                    projectCard(image)
                }
            }
        }
    }

    private func projectCard(_ image: ImageSummary) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("\(image.projectId ?? "Project") · \(image.agentId)")
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
            ImageStatusBadge(shownStatus(image), version: versionText(image.version))
            imageTable(image)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Tokens.Spacing.l)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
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
