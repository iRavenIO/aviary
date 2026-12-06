import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// One golden image version on the Images page (premium plan E6b): tag, version, project, size
/// and date, then Edit, New, Rename tag and Delete. Every value from the daemon is plain text.
/// A long tag or path is cut in the middle with the full value in the help text; the text
/// column takes the room the buttons leave, so a long value never pushes them out.
struct GoldenImageRow: View {
    let image: CustomImageSummary
    let golden: GoldenImagesModel
    /// False while the daemon is not running: the actions are off.
    let enabled: Bool

    var body: some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.m) {
            details
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(-1)
            if golden.renaming?.id == image.id {
                renameControls
            } else {
                actions
            }
        }
        .rowCardFrame(interactive: false)
        .background(
            Color.av.bgRaised,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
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
                        .avStyle("badge")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize()
                }
            }
            Text(verbatim: image.projectPath)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(image.projectPath)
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
                .buttonStyle(.primaryPill)
            Button("Cancel") { golden.cancelRename() }
                .buttonStyle(.secondaryPill)
                .keyboardShortcut(.cancelAction)
        }
        .fixedSize()
    }
}

/// The sizes of the golden image views, from the spacing steps.
enum GoldenImageMetrics {
    /// The tag field: room for 32 characters of a tag.
    static let tagFieldWidth = Tokens.Spacing.xl * 9
}
