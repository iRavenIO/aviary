import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// One golden image version on the Images page: tag, version, project, size
/// and date, then Edit, New, Rename tag and Delete. Every value from the daemon is plain text.
/// A long tag or path is cut in the middle with the full value in the help text; the text
/// column takes the room the buttons leave, so a long value never pushes them out.
struct GoldenImageRow: View {
    @Environment(\.closedKeys) private var closed
    let image: CustomImageSummary
    let golden: GoldenImagesModel
    /// False while the daemon is not running: the actions are off.
    let enabled: Bool

    var body: some View {
        // The buttons stand under the words where there is no room beside them.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: Tokens.Spacing.m) {
                details.frame(
                    minWidth: GoldenImageMetrics.wordsWidth,
                    idealWidth: GoldenImageMetrics.wordsWidth, maxWidth: .infinity,
                    alignment: .leading)
                controls
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                details
                controls
            }
        }
        .listRow()
    }

    @ViewBuilder private var controls: some View {
        if closed.off(.customImages) == nil {
            if golden.renaming?.id == image.id { renameControls } else { actions }
        }
    }

    private var tagText: String { image.tag?.rawValue ?? "No tag" }

    private var details: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: tagText)
                    .avStyle("bodyStrong")
                    .foregroundStyle(
                        image.tag == nil ? Color.av.textSecondary : Color.av.textPrimary
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(tagText)
                Text(verbatim: GoldenImagesModel.plain(image.version))
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                if image.inUse {
                    Text("In use")
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize()
                }
            }
            PathText(path: image.projectPath)
            Text(
                verbatim:
                    "\(Formatting.byteSize(image.sizeBytes)) · "
                    + Formatting.timestamp(image.createdAt)
            )
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Button("Edit") { golden.startEdit(image) }
                .buttonStyle(.secondaryPill)
                .help("Open a session from this version and create the next version of its series.")
            Button("New") {
                golden.startNew(projectRoot: image.projectPath, agentId: image.agentId)
            }
            .buttonStyle(.secondaryPill)
            .help("Open a session from the base image and create a new series.")
            Button("Rename Tag") { golden.beginRename(image) }
                .buttonStyle(.secondaryPill)
            Button("Delete") { golden.requestDelete(image) }
                .buttonStyle(.destructivePill)
                .help(image.inUse ? "A run uses this version." : "Delete this version.")
        }
        .fixedSize()
        .disabled(!enabled)
    }

    @ViewBuilder private var renameControls: some View {
        @Bindable var golden = golden
        HStack(spacing: Tokens.Spacing.s) {
            TextField("Tag, empty removes it", text: $golden.renameDraft)
                .aviaryField()
                .frame(width: GoldenImageMetrics.tagFieldWidth)
                .onSubmit { Task { await golden.commitRename() } }
            Button("Save") { Task { await golden.commitRename() } }
                .buttonStyle(.secondaryPill)
            Button("Cancel") { golden.cancelRename() }
                .buttonStyle(.secondaryPill)
                .keyboardShortcut(.cancelAction)
        }
        .fixedSize()
    }
}

/// The sizes of the golden image views, from the spacing steps.
enum GoldenImageMetrics {
    /// The least room of an image's words beside its buttons, then the tag field: room for 32 characters of a tag.
    static let wordsWidth = Tokens.Spacing.xl * 11
    static let tagFieldWidth = Tokens.Spacing.xl * 9
}
