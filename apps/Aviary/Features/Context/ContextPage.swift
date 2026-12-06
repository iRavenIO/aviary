import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Context page (point 19, task J9; amendment C71), top to bottom: the title row with
/// Refresh, one line on each way, the scope (Global or a project), then one card per source
/// (Claude Code on this Mac, Codex on this Mac, the project's .mcp.json) with one row per MCP
/// server: its name, kind, hosts, whether it has a secret, what is visible to the agent, the
/// daemon's notes, and a picker for its way. A change of way is written at once and the list
/// loads again. No secret value is ever shown; the reply does not carry one.
struct ContextPage: View {
    /// While the service is away, `ServiceNotice` speaks for the page.
    @Environment(\.serviceReachable) private var serviceReachable
    @State private var model: ContextPageModel
    /// The project folders to choose from, from the runs the app knows.
    let projects: [String]

    init(model: ContextPageModel, projects: [String] = []) {
        _model = State(initialValue: model)
        self.projects = projects
    }

    static let subtitle = "The MCP servers of this Mac and of the project, and how a run uses them."
    static let loadingSentence = "Loading the MCP servers."
    static let emptyTitle = "No MCP servers found"
    static let emptyMessage =
        "Aviary found no MCP server in Claude Code or Codex on this Mac, or in the project's "
        + ".mcp.json."
    static let globalId = ""

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await model.refresh() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Context", subtitle: Self.subtitle) {
                Button("Refresh") { Task { await model.refresh() } }
                    .buttonStyle(.secondaryPill(busy: model.isLoading))
                    .disabled(model.isLoading)
            }
            .padding(.bottom, Tokens.Spacing.s)
            ways
            if !projects.isEmpty { scope }
            if serviceReachable, let error = model.errorText {
                ResultLine(text: error, tone: .failure)
            }
            list
        }
        .pageColumn()
    }

    /// One line per way, so the picker's words are plain.
    private var ways: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            ForEach(McpWay.allCases, id: \.self) { way in
                Text(verbatim: ContextPageModel.meaning(of: way))
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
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
            if model.isLoading || !model.hasLoaded {
                LoadingStateView(sentence: Self.loadingSentence)
            } else if model.errorText == nil || !serviceReachable {
                EmptyStateView(
                    symbol: "puzzlepiece.extension", tint: .indigo, title: Self.emptyTitle,
                    message: Self.emptyMessage)
            }
            notes(model.groups.flatMap(\.notes) + model.generalNotes)
        } else {
            ForEach(model.groups) { group in
                SectionCard(group.title) {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                        if group.servers.isEmpty {
                            EmptyNote("No MCP server here.")
                        }
                        ForEach(group.servers) { line in
                            McpServerRowView(
                                line: line, saving: model.savingId == line.id,
                                disabled: model.savingId != nil
                            ) { way in
                                Task { await model.setWay(way, for: line) }
                            }
                        }
                        notes(group.notes)
                    }
                }
            }
            notes(model.generalNotes)
        }
    }

    @ViewBuilder private func notes(_ notes: [String]) -> some View {
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    Text(verbatim: note)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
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
        HStack(alignment: .top, spacing: Tokens.Spacing.m) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                HStack(spacing: Tokens.Spacing.s) {
                    Text(verbatim: line.name)
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: line.kindText)
                        .avStyle("mono")
                        .foregroundStyle(Color.av.textTertiary)
                        .lineLimit(1)
                }
                ForEach(details, id: \.self) { text in
                    Text(verbatim: text)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(line.notes.enumerated()), id: \.offset) { _, note in
                    Text(verbatim: note)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.relaxed)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Tokens.Spacing.s)
            if saving { ProgressView().controlSize(.small) }
            Picker("Way", selection: selection) {
                if line.way == nil { Text("Unknown").tag(McpWay?.none) }
                ForEach(McpWay.allCases, id: \.self) { way in
                    Text(ContextPageModel.title(of: way)).tag(McpWay?.some(way))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .disabled(disabled)
            .accessibilityLabel("Way of \(line.name)")
        }
        .rowCardFrame(interactive: false)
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
