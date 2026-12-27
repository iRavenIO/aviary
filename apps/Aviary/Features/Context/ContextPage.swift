import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Context page, top to bottom: the title row with
/// Refresh, one line on each way, the scope (Global or a project), then one card per source
/// the daemon names (and one for the project's .mcp.json) with one row per MCP
/// server: its name, kind, hosts, whether it has a secret, what is visible to the agent, the
/// daemon's notes, and a picker for its way. A change of way is written at once and the list
/// loads again. No secret value is ever shown; the reply does not carry one.
struct ContextPage: View {
    /// While the service is away, `ServiceNotice` speaks for the page.
    @Environment(\.serviceReachable) private var serviceReachable
    @State private var model: ContextPageModel
    /// The project folders to choose from, from the runs the app knows.
    let projects: [String]
    /// Opens New Run, for the button of the empty page.
    let newRun: () -> Void

    init(
        model: ContextPageModel, projects: [String] = [], newRun: @escaping () -> Void = {}
    ) {
        _model = State(initialValue: model)
        self.newRun = newRun
        self.projects = projects
    }

    static let subtitle = "The MCP servers of this Mac and of the project, and how a run uses them."
    static let loadingSentence = "Loading the MCP servers."
    static let emptyTitle = "No MCP servers found"
    /// What the empty page says, with the daemon's titles of the sources.
    static func emptyMessage(_ groups: [McpSourceGroup]) -> String {
        let places =
            groups.filter { $0.source != .project }.map(\.title)
            + ["the project's .mcp.json"]
        return "Aviary looks in "
            + places.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
            + ". Add a server there and look again. A run works without one."
    }
    static let waysTitle = "How a run uses a server"
    static let globalId = ""

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // An empty page says itself what failed.
        .toast(serviceReachable && !model.isEmpty ? model.errorText : nil)
        .task { await model.refresh() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Context", subtitle: Self.subtitle) {
                Button("Refresh") { Task { await model.refresh() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoading))
                    .disabled(model.isLoading)
            }
            if !projects.isEmpty { scope }
            list
            if !model.isEmpty { ways }
        }
        .pageColumn()
    }

    /// One line per way, so the words of the choice are plain. It comes after the servers, which
    /// are what the person came for.
    private var ways: some View {
        SectionCard(Self.waysTitle) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                ForEach(McpWay.allCases, id: \.self) { way in
                    Text(verbatim: ContextPageModel.meaning(of: way))
                        .avStyle("body")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .readableLine()
                }
            }
        }
    }

    private var scope: some View {
        FilterChips(
            options: [(Self.globalId, "All projects")]
                + projects.map { ($0, URL(fileURLWithPath: $0).lastPathComponent) },
            selection: Binding(
                get: { model.projectRoot ?? Self.globalId },
                set: { choose(project: $0) }))
    }

    private func choose(project id: String) {
        Task { await model.setProject(id.isEmpty ? nil : id) }
    }

    @ViewBuilder private var list: some View {
        if model.isEmpty {
            if !model.hasLoaded {
                ContentShape(sentence: Self.loadingSentence) { sampleCard }
            } else if let error = model.errorText, serviceReachable {
                ProblemStateView(
                    .failed, title: "The MCP servers could not be read", message: error,
                    kept: "The servers and your choices are kept.", actionTitle: "Try again",
                    busy: model.isLoading
                ) { Task { await model.refresh() } }
                .fillsPage()
            } else {
                EmptyStateView(
                    symbol: Tokens.Icons.Thing.context.symbol, title: Self.emptyTitle,
                    message: Self.emptyMessage(model.groups), actionTitle: "New Run", action: newRun
                )
                .fillsPage()
            }
            notes(model.groups.flatMap(\.notes) + model.generalNotes)
        } else {
            ForEach(model.groups) { group in
                SectionCard(group.title) {
                    VStack(alignment: .leading, spacing: 0) {
                        if group.servers.isEmpty {
                            EmptyNote("No MCP server here.")
                        }
                        ForEach(group.servers) { line in
                            if line.id != group.servers.first?.id { ListRowLine() }
                            McpServerRowView(
                                line: line, saving: model.savingId == line.id,
                                disabled: model.savingId != nil
                            ) { way in
                                Task { await model.setWay(way, for: line) }
                            }
                        }
                        if !group.notes.isEmpty {
                            notes(group.notes).padding(.top, Tokens.Spacing.s)
                        }
                    }
                }
            }
            notes(model.generalNotes)
        }
    }

    /// The shape of a card while the servers load; nobody sees its words.
    private var sampleCard: some View {
        SectionCard("An agent on this Mac") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(0..<3, id: \.self) { index in
                    if index > 0 { ListRowLine() }
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        Text("server name").avStyle("bodyStrong")
                        Text("Hosts: api.example.com").avStyle("caption")
                    }
                    .foregroundStyle(Color.av.textSecondary)
                    .listRow()
                }
            }
        }
    }

    @ViewBuilder private func notes(_ notes: [String]) -> some View {
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    NoteLine(text: note)
                }
            }
        }
    }
}

/// One MCP server: the name and its kind, the hosts, the secret flag, what the agent can see,
/// the daemon's notes, and the way picker at the right.
struct McpServerRowView: View {
    let line: McpServerLine
    let saving: Bool
    let disabled: Bool
    let choose: (McpWay) -> Void

    var body: some View {
        // The choice stands under the words where there is no room beside them.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: Tokens.Spacing.l) {
                words.frame(minWidth: 0, idealWidth: Self.wordsWidth, maxWidth: .infinity)
                choice
            }
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                words
                choice
            }
        }
        .listRow()
    }

    // With less room than this beside the choice, it stands under the words.
    private static let wordsWidth = 260.0

    private var words: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: line.name)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(line.name)
                Text(verbatim: line.kindText)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            ForEach(details, id: \.self) { text in
                Text(verbatim: text)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(line.notes.enumerated()), id: \.offset) { _, note in
                NoteLine(text: note, kind: .warning)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var choice: some View {
        if let lock = line.closed {
            ClosedValue(lock.value, note: lock.by).fixedSize()
        } else {
            openChoice
        }
    }

    private var openChoice: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if saving { ProgressView().controlSize(.small) }
            if line.way == nil {
                Text("Not known")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize()
            }
            PillTabBar(
                tabs: McpWay.allCases.map {
                    PillTab(
                        id: McpWay?.some($0), title: ContextPageModel.title(of: $0),
                        symbol: Self.symbol($0))
                },
                selection: selection
            )
            .fixedSize()
            .disabled(disabled)
            .accessibilityLabel("Way of \(line.name)")
        }
    }

    private static func symbol(_ way: McpWay) -> String {
        switch way {
        case .off: "nosign"
        case .copy: "doc.on.doc"
        case .connect: "point.3.connected.trianglepath.dotted"
        }
    }

    private var details: [String] {
        [line.hostsText.map { "Hosts: \($0)" }, line.secretText, line.visibleText]
            .compactMap { $0 }
    }

    private var selection: Binding<McpWay?> {
        Binding(
            get: { line.way },
            set: { way in if let way { choose(way) } })
    }
}
