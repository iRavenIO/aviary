import SwiftUI

/// One block of a tab of the detail window. The text is plain: it comes from the guest, so it is
/// never read as markup or as a link.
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

/// The window of a row, shown as a sheet over the trace: a title, tabs made for the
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
                .frame(maxHeight: .infinity, alignment: .top)
            } else {
                Spacer(minLength: 0)
            }
            HStack(spacing: Tokens.Spacing.s) {
                if let tab = current {
                    Button("Copy") { onCopy(tab.copyText) }
                        .buttonStyle(.secondaryPill)
                        .help("Copy all of \(tab.title)")
                        .accessibilityLabel("Copy the \(tab.title) tab")
                }
                Spacer(minLength: 0)
                Button("Close", action: onClose)
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(minWidth: 640, idealWidth: 720, minHeight: 440, idealHeight: 520)
        .background(Color.av.bgPopover)
        .onAppear { onSelectTab(current?.id ?? selected) }
        .onChange(of: selected) { onSelectTab(selected) }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.s) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: title)
                    .font(Font.av(Tokens.textStyle("dialogTitle")))
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(title)
                    .accessibilityAddTraits(.isHeader)
                if let position {
                    Text(verbatim: position)
                        .font(Font.av(Tokens.textStyle("caption")).monospacedDigit())
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            Spacer(minLength: Tokens.Spacing.m)
            Button {
                onPrevious?()
            } label: {
                Label("Previous", systemImage: "chevron.up")
            }
            .buttonStyle(.secondaryPill)
            .keyboardShortcut("[", modifiers: .command)
            .disabled(onPrevious == nil)
            .help("The event above in the list (⌘[)")
            Button {
                onNext?()
            } label: {
                Label("Next", systemImage: "chevron.down")
            }
            .buttonStyle(.secondaryPill)
            .keyboardShortcut("]", modifiers: .command)
            .disabled(onNext == nil)
            .help("The event below in the list (⌘])")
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
            section(title) { well { JSONText(text) } }
        case .text(let title, let text):
            section(title) {
                well {
                    Text(verbatim: text)
                        .font(Font.av(Tokens.textStyle("mono")))
                        .foregroundStyle(Color.av.textPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case .message(let title, let text):
            section(title) {
                Text(verbatim: text)
                    .font(Font.av(Tokens.textStyle("body")))
                    .foregroundStyle(Color.av.textSecondary)
            }
        case .loading:
            DetailLoading()
        }
    }

    /// The ground of code and logs: the one of the page, a step below the dialog in both themes.
    private func well<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(Tokens.Spacing.m)
            .background(
                Color.av.bgWindow,
                in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
    }

    private func section<Content: View>(_ title: String?, @ViewBuilder content: () -> Content)
        -> some View
    {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let title {
                Text(title)
                    .font(Font.av(Tokens.textStyle("cardTitle")))
                    .foregroundStyle(Color.av.textPrimary)
                    .accessibilityAddTraits(.isHeader)
            }
            content()
        }
    }

    private func table(_ rows: [KeyValueRow]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Rectangle().fill(Color.av.separator).frame(height: 1) }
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

/// The shape of a detail that is still read: lines of text, still, with a word for it. It shows
/// after 400 ms, so a quick answer does not flash.
private struct DetailLoading: View {
    @Environment(\.avStaticLayout) private var staticLayout
    @State private var shown = false

    static let delay = Duration.milliseconds(400)
    /// The length of each line, as a share of the width.
    static let lines = [0.55, 0.8, 0.7, 0.4]

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            Text("Loading the details")
                .font(Font.av(Tokens.textStyle("body")))
                .foregroundStyle(Color.av.textSecondary)
            ForEach(Self.lines, id: \.self) { share in
                GeometryReader { proxy in
                    RoundedRectangle(cornerRadius: Tokens.Radius.bone, style: .continuous)
                        .fill(BoneColor())
                        .frame(width: proxy.size.width * share)
                }
                .frame(height: Tokens.Spacing.l)
            }
            .accessibilityHidden(true)
        }
        .opacity(shown || staticLayout ? 1 : 0)
        .task {
            try? await Task.sleep(for: Self.delay)
            shown = true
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
