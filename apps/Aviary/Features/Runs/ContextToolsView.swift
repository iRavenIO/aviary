import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// "Tools given to the agent": the MCP servers with a switch
/// each, the built-in tools used so far, and the plugins note. A switch is saved for this run
/// and read when the agent starts again; "Restart the agent" stops it and resumes the same
/// conversation.
struct ContextToolsView: View {
    let model: RunToolsModel
    let events: [Event]

    var body: some View {
        let rows = model.rows(events: events)
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            if !model.runActive { plain(RunToolsText.ended) }
            group(RunToolsText.mcpTitle) {
                if rows.isEmpty {
                    plain(RunToolsText.none)
                } else {
                    ForEach(rows) { row in line(row) }
                }
            }
            applies
            let builtIn = ToolsListing.builtIn(events: events)
            if !builtIn.isEmpty {
                group(RunToolsText.builtInTitle) {
                    Text(verbatim: builtIn.joined(separator: ", "))
                        .font(Font.av(Tokens.textStyle("mono")))
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    caption(RunToolsText.builtInNote)
                }
            }
            group(RunToolsText.pluginsTitle) { caption(RunToolsText.pluginsNote) }
        }
        .task { await model.load() }
        .confirmationDialog(
            RunToolsText.confirmTitle,
            isPresented: Binding(
                get: { model.confirmingRestart }, set: { model.confirmingRestart = $0 }),
            titleVisibility: .visible
        ) {
            Button(RunToolsText.restart) { Task { await model.restart() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(RunToolsText.confirmBody)
        }
    }

    private var applies: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Tokens.Spacing.s) {
                    appliesText.lineLimit(1)
                    Spacer(minLength: Tokens.Spacing.s)
                    restartButton
                }
                VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                    appliesText.fixedSize(horizontal: false, vertical: true)
                    restartButton
                }
            }
            if let message = model.message { ResultLine(text: message, tone: .failure) }
            if model.restartedAs != nil {
                ResultLine(text: RunToolsText.restarted, tone: .success)
            }
        }
    }

    private var appliesText: some View {
        Text(RunToolsText.appliesLater)
            .avStyle("body")
            .foregroundStyle(model.pendingRestart ? Color.av.textPrimary : Color.av.textSecondary)
    }

    private var restartButton: some View {
        Button(model.isRestarting ? RunToolsText.restarting : RunToolsText.restart) {
            model.requestRestart()
        }
        .buttonStyle(.secondaryPill(busy: model.isRestarting))
        .disabled(!model.runActive || model.isRestarting)
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
        -> some View
    {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(verbatim: title)
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    /// One server: its name, where it comes from and the switch at the right edge.
    private func line(_ row: ToolRow) -> some View {
        let origin = [row.origin.label, row.transport].compactMap { $0 }.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 0) {
            toggle(row, origin: origin)
            // Outside the switch, so the reason stays readable when the switch is off limits.
            if let note = row.note { caption(note) }
        }
    }

    private func toggle(_ row: ToolRow, origin: String) -> some View {
        Toggle(
            isOn: Binding(
                get: { row.given && model.isOn(row.name) },
                set: { value in Task { await model.set(row.name, on: value) } })
        ) {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: row.name)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                caption(origin)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.aviaryRow)
        .disabled(!(row.switchable && model.runActive))
        .help(row.name)
    }

    private func plain(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
