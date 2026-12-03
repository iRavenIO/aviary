import SwiftUI

/// One block of a tab of the detail window. The text is plain: it comes from the guest, so it is
/// never read as markup or as a link (M5 plan ruling E11).
public enum DetailBlock: Equatable, Sendable {
    /// Key and value lines; a key can repeat, as a header name can.
    case table(title: String?, rows: [KeyValueRow])
    /// Pretty printed JSON.
    case json(title: String?, text: String)
    case text(title: String?, text: String)
    /// A sentence where there is nothing to show, with the part it belongs to.
    case message(title: String?, String)
    case loading
}

public struct DetailWindowTab: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let blocks: [DetailBlock]
    /// What the Copy button of the tab puts on the pasteboard.
    public let copyText: String

    public init(id: String, title: String, blocks: [DetailBlock], copyText: String) {
        self.id = id
        self.title = title
        self.blocks = blocks
        self.copyText = copyText
    }
}

/// The window of a row (ruling E28), shown as a sheet over the trace: a title, tabs made for the
/// kind of row, a Copy button per tab, Previous and Next, and Close (Escape).
public struct EventDetailWindow: View {
    let title: String
    let position: String?
    let tabs: [DetailWindowTab]
    let onPrevious: (() -> Void)?
    let onNext: (() -> Void)?
    let onClose: () -> Void
    let onCopy: (String) -> Void
    /// Told which tab is shown, so the caller can load what only that tab needs.
    let onSelectTab: (String) -> Void
    @State private var selected: String

    public init(
        title: String, position: String? = nil, tabs: [DetailWindowTab], initialTab: String? = nil,
        onPrevious: (() -> Void)? = nil, onNext: (() -> Void)? = nil,
        onClose: @escaping () -> Void, onCopy: @escaping (String) -> Void = { _ in },
        onSelectTab: @escaping (String) -> Void = { _ in }
    ) {
        self.onSelectTab = onSelectTab
        self.title = title
        self.position = position
        self.tabs = tabs
        self.onPrevious = onPrevious
        self.onNext = onNext
        self.onClose = onClose
        self.onCopy = onCopy
        let start = tabs.contains { $0.id == initialTab } ? initialTab : tabs.first?.id
        self._selected = State(initialValue: start ?? "")
    }

    private var current: DetailWindowTab? {
        tabs.first { $0.id == selected } ?? tabs.first
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            header
            if tabs.count > 1 {
                PillTabBar(
                    tabs: tabs.map {
                        PillTab(id: $0.id, title: $0.title, symbol: Self.symbol($0.title))
                    },
                    selection: Binding(
                        get: { current?.id ?? selected }, set: { selected = $0 }))
            }
            if let tab = current {
                AvScroll {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                        ForEach(Array(tab.blocks.enumerated()), id: \.offset) { _, block in
                            view(of: block)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                HStack {
                    Button("Copy") { onCopy(tab.copyText) }
                        .controlSize(.small)
                        .accessibilityLabel("Copy the \(tab.title) tab")
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(Tokens.Spacing.l)
        .frame(minWidth: 640, idealWidth: 720, minHeight: 440, idealHeight: 520)
        .background(Color.av.bgWindow)
        .onAppear { onSelectTab(current?.id ?? selected) }
        .onChange(of: selected) { onSelectTab(selected) }
    }

    private var header: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(verbatim: title)
                .font(Font.av(Tokens.textStyle("title")))
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Tokens.Spacing.m)
            if let position {
                Text(verbatim: position)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textTertiary)
            }
            Button {
                onPrevious?()
            } label: {
                Label("Previous", systemImage: "chevron.up")
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(onPrevious == nil)
            .controlSize(.small)
            Button {
                onNext?()
            } label: {
                Label("Next", systemImage: "chevron.down")
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(onNext == nil)
            .controlSize(.small)
            Button("Close", action: onClose)
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)
        }
    }

    static func symbol(_ title: String) -> String {
        switch title {
        case "Overview": "list.bullet"
        case "Request", "Input": "arrow.up.right"
        case "Response", "Result": "arrow.down.left"
        case "Text": "text.alignleft"
        default: "info.circle"
        }
    }

    @ViewBuilder private func view(of block: DetailBlock) -> some View {
        switch block {
        case .table(let title, let rows):
            section(title) { table(rows) }
        case .json(let title, let text):
            section(title) { JSONText(text) }
        case .text(let title, let text):
            section(title) {
                Text(verbatim: text)
                    .font(Font.av(Tokens.textStyle("mono")))
                    .foregroundStyle(Color.av.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .message(let title, let text):
            section(title) {
                Text(verbatim: text)
                    .font(Font.av(Tokens.textStyle("body")))
                    .foregroundStyle(Color.av.textSecondary)
            }
        case .loading:
            HStack(spacing: Tokens.Spacing.s) {
                ProgressView().controlSize(.small)
                Text("Loading...")
                    .font(Font.av(Tokens.textStyle("body")))
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
    }

    private func section<Content: View>(_ title: String?, @ViewBuilder content: () -> Content)
        -> some View
    {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let title {
                Text(title)
                    .font(Font.av(Tokens.textStyle("section")))
                    .foregroundStyle(Color.av.textTertiary)
                    .textCase(.uppercase)
                    .accessibilityAddTraits(.isHeader)
            }
            content()
        }
    }

    private func table(_ rows: [KeyValueRow]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Divider().overlay(Color.av.separator) }
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.l) {
                    Text(verbatim: row.key)
                        .font(Font.av(Tokens.textStyle("body")))
                        .foregroundStyle(Color.av.textSecondary)
                        .frame(width: 160, alignment: .leading)
                    Text(verbatim: row.value)
                        .font(Font.av(Tokens.textStyle(row.monospaced ? "mono" : "body")))
                        .foregroundStyle(Color.av.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: Tokens.RowHeight.tableRow)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

#Preview("EventDetailWindow · Dark") {
    PreviewPanel(scheme: .dark) { EventDetailGallery() }
}

#Preview("EventDetailWindow · Light") {
    PreviewPanel(scheme: .light) { EventDetailGallery() }
}

private struct EventDetailGallery: View {
    var body: some View {
        EventDetailWindow(
            title: "Net: GET registry.npmjs.org/express",
            position: "3 of 40",
            tabs: [
                DetailWindowTab(
                    id: "Overview", title: "Overview",
                    blocks: [
                        .table(
                            title: nil,
                            rows: [
                                KeyValueRow(key: "Method", value: "GET"),
                                KeyValueRow(key: "Host", value: "registry.npmjs.org"),
                            ])
                    ], copyText: "Method: GET"),
                DetailWindowTab(
                    id: "Request", title: "Request",
                    blocks: [.json(title: "Body", text: "{\n  \"a\": 1\n}")], copyText: "{}"),
            ], onClose: {}
        )
        .frame(width: 640, height: 440)
    }
}
