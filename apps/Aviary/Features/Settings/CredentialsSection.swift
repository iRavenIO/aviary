import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif

/// The Credentials section of Settings (plan M6b task 1). It lists the slots and has two ways to
/// add one. The secret field has no echo and is cleared by the model after every save.
struct CredentialsSection: View {
    let model: CredentialsModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("Credentials").avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                if !model.isAvailable {
                    note("The Aviary service is not available, so credentials cannot be shown.")
                } else {
                    slotList
                    chooser
                    if let choice = model.choice { form(choice) }
                    if let text = model.errorText {
                        Text(text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                    }
                }
            }
            .padding(.horizontal, Tokens.Spacing.l)
            .padding(.vertical, Tokens.Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        }
        .task { await model.refresh() }
        // The field's own String copy cannot be wiped, so do not keep a typed token around when
        // the person leaves the page or the app.
        .onDisappear { model.discardForm() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.discardForm() }
        }
    }

    // MARK: Pieces

    @ViewBuilder private var slotList: some View {
        if model.credentials.isEmpty {
            note("No credential is stored. Add one below.")
        } else {
            ForEach(model.credentials, id: \.slot) { slot in
                HStack(spacing: Tokens.Spacing.l) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(slot.label).avStyle("body").foregroundStyle(Color.av.textPrimary)
                        Text("\(slot.slot) \u{2022} \(slot.hosts.joined(separator: ", "))")
                            .avStyle("mono").foregroundStyle(Color.av.textSecondary)
                        Text(slot.hasSecret ? "Secret stored" : "No secret stored")
                            .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                    }
                    Spacer(minLength: Tokens.Spacing.m)
                    if model.pendingRemoval == slot.slot {
                        Text("Remove it?").avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                        Button("Remove") { Task { await model.confirmRemove() } }
                        Button("Cancel") { model.cancelRemove() }
                    } else {
                        Button("Remove") { model.askRemove(slot.slot) }
                            .disabled(model.isBusy)
                    }
                }
                .frame(minHeight: Tokens.RowHeight.tableRow)
            }
        }
    }

    private var chooser: some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(CredentialChoice.allCases, id: \.self) { choice in
                Button(choice.title) {
                    model.open(model.choice == choice ? nil : choice)
                }
                .disabled(model.isBusy)
            }
        }
    }

    @ViewBuilder private func form(_ choice: CredentialChoice) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(choice.title).avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
            if choice == .subscription {
                note("Run this command in a terminal, then paste the token it prints.")
                HStack(spacing: Tokens.Spacing.s) {
                    Text(CredentialChoice.tokenCommand).avStyle("mono")
                        .foregroundStyle(Color.av.textPrimary).textSelection(.enabled)
                    Button("Copy") { copy(CredentialChoice.tokenCommand) }
                }
            } else {
                note("Paste an Anthropic API key.")
            }
            @Bindable var bound = model
            SecureField("Secret", text: $bound.secret)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 420)
            HStack(spacing: Tokens.Spacing.s) {
                Button("Save") { Task { await model.save() } }
                    .disabled(model.isBusy)
                Button("Cancel") { model.open(nil) }
                    .disabled(model.isBusy)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
    }

    private func copy(_ text: String) {
        #if canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
