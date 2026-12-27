import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The "Files of the agent" group of the Context tab. The text of a file is
/// untrusted: it is shown only through `Text(verbatim:)`, never as Markdown or links.
struct RunContextFiles: View {
    let model: ContextFilesModel

    @Environment(\.closedKeys) private var closed

    var body: some View {
        if let lock = closed.off(.contextFiles) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                CardHead(ContextFilesText.group) { EmptyView() }
                ClosedValue(lock.value, note: lock.by)
            }
        } else {
            open
        }
    }

    private var open: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            CardHead(ContextFilesText.group) {
                Button(buttonTitle) { Task { await model.load() } }
                    .buttonStyle(.secondaryPill(busy: model.state == .loading))
                    .disabled(model.state == .loading)
                    .accessibilityLabel("\(buttonTitle), \(ContextFilesText.group)")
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
            LoadingStateView(sentence: ContextFilesText.loading, shape: .rows(2))
        case .failed(let message):
            ResultLine(text: message, tone: .failure)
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
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                if let word = ContextFilesText.word(entry.status) {
                    StateBadge(word, tone: tone(entry.status), symbol: symbol(entry.status))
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
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, Tokens.Spacing.xs)
    }

    private func symbol(_ status: ContextEntryStatus) -> String {
        switch status {
        case .ok: Tokens.Icons.State.done.symbol
        case .notFound: "minus.circle"
        case .refused: Tokens.Icons.State.refused.symbol
        case .failed: Tokens.Icons.State.failed.symbol
        }
    }

    private func tone(_ status: ContextEntryStatus) -> Color {
        switch status {
        case .ok, .notFound: Color.av.textTertiary
        case .refused: Color.av.relaxed
        case .failed: Color.av.degraded
        }
    }

    private func fileRow(_ entry: ContextEntryListing, index: Int, file: ContextFileItem)
        -> some View
    {
        let name = file.name.isEmpty ? entry.title : file.name
        return Button {
            Task { await model.open(entry: entry, index: index) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                LineIcon("doc.text")
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                    .foregroundStyle(Color.av.textSecondary)
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.link)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Tokens.Spacing.s)
                Text(verbatim: SessionText.bytes(Int64(file.size)))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .monospacedDigit()
                    .fixedSize()
            }
        }
        .buttonStyle(ContextRowButtonStyle())
        // The row's ground reaches past the column, so its icon stands under the head.
        .padding(.horizontal, -Tokens.Spacing.m)
        .help(name)
        .accessibilityLabel("\(name), \(SessionText.bytes(Int64(file.size)))")
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The sheet of one opened file: plain, selectable, scrollable text. States: loading, not
/// readable, the text, and the text cut at its limit.
struct ContextFileSheet: View {
    let model: ContextFilesModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            if let file = model.opened {
                ContextFileSheetBody(file: file)
            } else if let error = model.openError {
                ResultLine(text: error, tone: .failure)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            } else {
                LoadingStateView(sentence: Self.loading, shape: .text(lines: 6))
                Spacer(minLength: 0)
            }
            HStack {
                Spacer()
                Button(ContextFilesText.close) { model.close() }
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(minWidth: 560, maxWidth: .infinity, minHeight: 360, alignment: .topLeading)
        .background(Color.av.bgPopover)
    }

    static let loading = "Reading the file."
}

/// The title, the text and the truncation line of an opened file.
struct ContextFileSheetBody: View {
    let file: OpenedContextFile

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(verbatim: file.title)
                .avStyle("dialogTitle")
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: "\(file.name), \(SessionText.bytes(Int64(file.size)))")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if file.truncated {
                ResultLine(
                    text: ContextFilesText.truncated(
                        shown: file.text.utf8.count, of: file.size), tone: .neutral)
            }
            AvScroll([.vertical, .horizontal]) {
                Text(verbatim: file.text)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .padding(Tokens.Spacing.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                Color.av.bgWindow,
                in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
        }
    }
}
