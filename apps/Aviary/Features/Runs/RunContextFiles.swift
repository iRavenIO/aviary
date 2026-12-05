import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The "Files of the agent" group of the Context tab (ruling S9). The text of a file is
/// untrusted: it is shown only through `Text(verbatim:)`, never as Markdown or links.
struct RunContextFiles: View {
    let model: ContextFilesModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(ContextFilesText.group)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                Button(buttonTitle) { Task { await model.load() } }
                    .buttonStyle(.secondaryPill(busy: model.state == .loading))
                    .disabled(model.state == .loading)
            }
            content
        }
        .sheet(
            isPresented: Binding(
                get: { model.sheetShown }, set: { if !$0 { model.close() } })
        ) {
            ContextFileSheet(model: model)
        }
    }

    private var buttonTitle: String {
        switch model.state {
        case .idle: ContextFilesText.load
        default: ContextFilesText.reload
        }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .idle:
            note(ContextFilesText.hint)
        case .loading:
            note(ContextFilesText.loading)
        case .failed(let message):
            note(message, color: Color.av.textSecondary)
        case .loaded(let entries):
            if entries.isEmpty {
                note(ContextFilesText.noEntries)
            } else {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    entryView(entry)
                }
            }
        }
    }

    private func entryView(_ entry: ContextEntryListing) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: entry.title)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                if let word = ContextFilesText.word(entry.status) {
                    Text(verbatim: word)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                }
            }
            if entry.status == .ok {
                if entry.files.isEmpty {
                    note(ContextFilesText.noFiles)
                }
                ForEach(Array(entry.files.enumerated()), id: \.offset) { index, file in
                    fileRow(entry, index: index, file: file)
                }
            }
        }
        .rowCardFrame(interactive: false)
    }

    private func fileRow(_ entry: ContextEntryListing, index: Int, file: ContextFileItem)
        -> some View
    {
        let name = file.name.isEmpty ? entry.title : file.name
        return Button {
            Task { await model.open(entry: entry, index: index) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: name)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Tokens.Spacing.s)
                Text(verbatim: SessionText.bytes(Int64(file.size)))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .monospacedDigit()
                    .fixedSize()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .rowCardFrame()
        .accessibilityLabel("\(name), \(SessionText.bytes(Int64(file.size)))")
    }

    private func note(_ text: String, color: Color = Color.av.textTertiary) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The sheet of one opened file: plain, selectable, scrollable text.
struct ContextFileSheet: View {
    let model: ContextFilesModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let file = model.opened {
                ContextFileSheetBody(file: file)
            } else if let error = model.openError {
                Text(verbatim: error)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .textSelection(.enabled)
            } else {
                Text(verbatim: ContextFilesText.loading)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
            }
            HStack {
                Spacer()
                Button(ContextFilesText.close) { model.close() }
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Tokens.Spacing.m)
        .frame(minWidth: 560, minHeight: 360)
    }
}

/// The title, the text and the truncation line of an opened file.
struct ContextFileSheetBody: View {
    let file: OpenedContextFile

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(verbatim: file.title)
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
            Text(verbatim: "\(file.name), \(SessionText.bytes(Int64(file.size)))")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if file.truncated {
                Text(
                    verbatim: ContextFilesText.truncated(
                        shown: file.text.utf8.count, of: file.size)
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            }
            AvScroll([.vertical, .horizontal]) {
                Text(verbatim: file.text)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(Color.av.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxHeight: .infinity)
        }
    }
}
