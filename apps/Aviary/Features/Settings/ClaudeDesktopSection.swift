import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif

/// The Claude Desktop tab of Settings (desktop SSH plan, D8): one switch, the status, the one
/// step left in Claude Desktop, the folders the agent can use and the state of the Desktop run.
struct ClaudeDesktopSection: View {
    let model: ClaudeDesktopModel
    let runs: [RunSummary]
    let stop: (String) async -> Void
    @State private var editing = false
    @State private var editText = ""
    @State private var editError: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            SectionCard("Claude Desktop") { switchRows }
            if model.status != .off {
                SectionCard("Next step") { stepRows }
            }
            SectionCard("Folders the agent can use") { folderRows }
            SectionCard("Folders Claude Desktop can always change") { writableRows }
            SectionCard("Desktop run") { runRows }
            Text(ClaudeDesktopModel.limits)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task { await model.refresh() }
        .sheet(
            isPresented: Binding(get: { model.confirming }, set: { model.confirming = $0 })
        ) { confirmSheet }
        .sheet(isPresented: $editing) { editSheet }
    }

    // MARK: Switch

    private var switchRows: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Toggle(
                "Use Aviary from Claude Desktop",
                isOn: Binding(
                    get: { model.status != .off },
                    set: { on in
                        if on {
                            if model.status == .off { model.askToEnable() }
                        } else {
                            Task { await model.disable() }
                        }
                    })
            )
            .toggleStyle(.aviary)
            .disabled(model.isWorking)
            HStack(spacing: Tokens.Spacing.m) {
                Text("Status")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                Text(model.status.word)
                    .avStyle("body")
                    .foregroundStyle(
                        model.status == .needsRepair ? Color.av.degraded : Color.av.textPrimary)
                if model.status == .needsRepair {
                    Button("Repair") { Task { await model.repair() } }
                        .buttonStyle(.secondaryPill)
                        .disabled(model.isWorking)
                }
            }
            if let message = model.message {
                ResultLine(text: message, tone: model.messageTone.resultLineTone)
            }
        }
    }

    var confirmSheet: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            Text("Use Aviary from Claude Desktop?").avStyle("title")
                .foregroundStyle(Color.av.textPrimary)
            Text(ClaudeDesktopModel.confirmText)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Tokens.Spacing.m) {
                Spacer()
                Button("Cancel") { model.cancelEnable() }
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
                Button("Turn on") { Task { await model.confirmEnable() } }
                    .buttonStyle(.primaryPill)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(width: 440)
    }

    // MARK: Step

    private var stepRows: some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.l) {
            Text(ClaudeDesktopModel.nextStep)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: Tokens.Spacing.m)
            Button("Copy") { copy(ClaudeDesktopModel.nextStep) }
                .buttonStyle(.secondaryPill)
        }
    }

    // MARK: Folders

    private var folderRows: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if let error = model.rootsLoadError {
                ResultLine(text: error, tone: .failure)
            } else if model.roots.isEmpty {
                Text("No folder is listed yet.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            } else {
                ForEach(model.roots, id: \.self) { path in
                    Text(path)
                        .avStyle("mono")
                        .foregroundStyle(Color.av.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            if !model.skippedRoots.isEmpty {
                Text(
                    model.rootsFromRunningRun
                        ? "Left out of the running Desktop run:"
                        : "These would be left out (checked quickly, not opened):"
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                ForEach(model.skippedRoots, id: \.path) { folder in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.path)
                            .avStyle("mono")
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(folder.reason)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack(spacing: Tokens.Spacing.m) {
                Text(
                    model.customRoots
                        ? "Your own list."
                        : "The visible folders in your home folder, not Library, bin, "
                            + "Applications or program folders."
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                Spacer(minLength: Tokens.Spacing.m)
                Button("Edit") {
                    editText = model.rootsText
                    editError = nil
                    editing = true
                }
                .buttonStyle(.secondaryPill)
            }
        }
    }

    // MARK: Folders Claude Desktop can always change (desktop SSH plan, 9.4)

    private var writableRows: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if model.writableFolders.isEmpty {
                Text(
                    "None yet. Every folder is read-only until you allow Claude Desktop to change "
                        + "files in it."
                )
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(model.writableFolders, id: \.self) { path in
                    HStack(spacing: Tokens.Spacing.m) {
                        Text(path)
                            .avStyle("mono")
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Tokens.Spacing.m)
                        Button("Remove") { Task { await model.removeWritable(path) } }
                            .buttonStyle(.secondaryPill)
                    }
                }
                Text("A removed folder is read-only again when the Desktop run starts next.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var editSheet: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            Text("Folders the agent can use").avStyle("title")
                .foregroundStyle(Color.av.textPrimary)
            Text("One folder path on each line. Leave the list empty to use your home folders.")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $editText)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(Tokens.Spacing.s)
                .frame(height: 160)
                .background(Color.av.bgWindow, in: RoundedRectangle(cornerRadius: 8))
            if let editError {
                ResultLine(text: editError, tone: .failure)
            }
            HStack(spacing: Tokens.Spacing.m) {
                Spacer()
                Button("Cancel") { editing = false }
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    saving = true
                    Task {
                        editError = await model.saveRoots(editText)
                        saving = false
                        if editError == nil { editing = false }
                    }
                }
                .buttonStyle(.primaryPill)
                .keyboardShortcut(.defaultAction)
                .disabled(saving)
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(width: 480)
    }

    // MARK: Run

    private var runRows: some View {
        let state = ClaudeDesktopModel.runState(runs)
        return HStack(spacing: Tokens.Spacing.l) {
            Text(state.word)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
            Spacer(minLength: Tokens.Spacing.m)
            Button("Stop") {
                if let run = ClaudeDesktopModel.desktopRun(runs) {
                    Task { await stop(run.id) }
                }
            }
            .buttonStyle(.secondaryPill)
            .disabled(state == .notRunning)
        }
        .frame(minHeight: Tokens.RowHeight.tableRow)
    }

    private func copy(_ text: String) {
        #if canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
