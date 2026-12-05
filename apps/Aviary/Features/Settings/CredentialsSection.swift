import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Credentials card of Settings (plan M6b task 1, wave 14 ruling N9). One row per sign-in way
/// of the agent's definition. The secret field has no echo and is cleared by the model after
/// every save.
struct CredentialsSection: View {
    let model: CredentialsModel
    @State private var signIn: SignInSetupModel
    @Environment(\.scenePhase) private var scenePhase

    init(model: CredentialsModel) {
        self.model = model
        _signIn = State(
            initialValue: SignInSetupModel(host: LiveSignInHostCommand(), sink: model))
    }

    var body: some View {
        SectionCard("Credentials") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                SignInWayRows(model: model, signIn: signIn)
            }
        }
        .task { await model.refresh() }
        // The field's own String copy cannot be wiped, so do not keep a typed token around when
        // the person leaves the page or the app.
        .onDisappear { model.discardForm() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.discardForm() }
        }
    }
}

/// The rows of the agent's sign-in ways, in the definition's order. Settings and the Setup window
/// both show them.
struct SignInWayRows: View {
    let model: CredentialsModel
    let signIn: SignInSetupModel
    /// The id of the way whose setup command is open in a terminal, or nil.
    @State private var terminalWayId: String?
    /// A new value builds a new terminal, so a second run starts on an empty screen.
    @State private var runCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            if !model.isAvailable {
                EmptyNote("The Aviary service is not available, so credentials cannot be shown.")
            } else if model.ways.isEmpty {
                EmptyNote("No sign-in way is listed for this agent.")
            } else {
                ForEach(model.ways, id: \.id) { way in
                    row(way)
                }
                if let text = model.errorText {
                    Text(text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                }
            }
        }
        .onChange(of: model.way?.id) { _, _ in closeTerminal() }
        .onDisappear { closeTerminal() }
    }

    // MARK: Pieces

    @ViewBuilder private func row(_ way: SignInWay) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.l) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    HStack(spacing: Tokens.Spacing.s) {
                        Text(way.title).avStyle("body").foregroundStyle(Color.av.textPrimary)
                        if model.currentWayId == way.id {
                            Text("Used by default").avStyle("caption")
                                .foregroundStyle(Color.av.textSecondary)
                        }
                    }
                    if let hint = way.hint {
                        Text(hint).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                    }
                    Text(CredentialsModel.stateText(way)).avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
                Spacer(minLength: Tokens.Spacing.m)
                actions(way)
            }
            .frame(minHeight: Tokens.RowHeight.tableRow)
            if model.way?.id == way.id { form(way) }
        }
    }

    @ViewBuilder private func actions(_ way: SignInWay) -> some View {
        if model.pendingRemovalWay?.id == way.id {
            Text(
                way.state == .storedInOldSlot
                    ? "Remove the secret in the old slot \(way.credential)?" : "Remove it?"
            )
            .avStyle("caption").foregroundStyle(Color.av.textSecondary)
            Button("Remove") { Task { await model.confirmRemove() } }
            Button("Cancel") { model.cancelRemove() }
        } else {
            Button(model.way?.id == way.id ? "Close" : (way.state == .empty ? "Set" : "Change")) {
                model.openWay(model.way?.id == way.id ? nil : way)
            }
            .disabled(model.isBusy)
            if way.state != .empty {
                Button("Remove") { model.askRemove(way: way) }
                    .disabled(model.isBusy)
            }
        }
    }

    @ViewBuilder private func form(_ way: SignInWay) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            if case .hostCommand(let argv, _) = way.setup {
                note("Run the command here, or run it in a terminal and paste the token below.")
                Button("Run \(argv.joined(separator: " "))") {
                    runCount += 1
                    terminalWayId = way.id
                }
                .disabled(model.isBusy)
                if terminalWayId == way.id {
                    SignInTerminal(model: signIn, way: way).id(runCount)
                }
            } else {
                note("Paste the secret.")
            }
            @Bindable var bound = model
            SecureField("Secret", text: $bound.secret)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: PageLayout.columnMinWidth)
            HStack(spacing: Tokens.Spacing.s) {
                Button("Save") { Task { await model.save() } }
                    .disabled(model.isBusy)
                Button("Cancel") { model.openWay(nil) }
                    .disabled(model.isBusy)
            }
        }
    }

    private func closeTerminal() {
        terminalWayId = nil
        signIn.cancel()
    }

    private func note(_ text: String) -> some View {
        Text(text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
    }
}
