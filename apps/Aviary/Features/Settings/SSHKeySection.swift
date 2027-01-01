import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The first card of the Keys tab: the one SSH key that runs may use.
struct SSHKeySection: View {
    @Bindable var model: SSHKeyModel

    static let explanation =
        "For Git over SSH. The key stays in its file on this Mac; a run only asks for a "
        + "signature, and Aviary asks you first."

    var body: some View {
        SectionCard("SSH key") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                caption(Self.explanation)
                if !model.isAvailable {
                    EmptyNote(AllSettingsText.unavailable)
                } else {
                    row
                    if model.waitingPath != nil { passphraseForm }
                }
                if let text = model.state?.problem ?? model.errorText {
                    ResultLine(text: text, tone: .failure)
                }
            }
        }
        .task { await model.refresh() }
    }

    private var row: some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.m) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: Self.title(model.state)).avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                if let text = Self.detail(model.state) { caption(text) }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: Tokens.Spacing.s)
            Button(model.state?.path == nil ? "Choose a key" : "Change") { chooseFile() }
                .buttonStyle(.secondaryPill(busy: model.isBusy))
            if model.state?.path != nil {
                Button("Remove") { Task { await model.remove() } }
                    .buttonStyle(.destructivePill)
                    .accessibilityLabel("Stop using this SSH key")
            }
        }
        .disabled(model.isBusy)
    }

    static func title(_ state: SSHKeyState?) -> String {
        guard let state else { return "Not known" }
        if let path = state.path { return (path as NSString).abbreviatingWithTildeInPath }
        return state.macHasKey ? "The keys of the Mac's SSH agent" : "No key"
    }

    static func detail(_ state: SSHKeyState?) -> String? {
        guard let state else { return nil }
        if let fingerprint = state.fingerprint {
            return state.hasPassphrase
                ? "\(fingerprint), passphrase in the Keychain" : fingerprint
        }
        return state.macHasKey
            ? "They are gone after a restart of the Mac. A key chosen here stays."
            : "A run cannot use Git over SSH."
    }

    private var passphraseForm: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            caption("This key has a passphrase. Aviary keeps it in the Keychain.")
            SecureField("Passphrase", text: $model.passphrase)
                .aviaryField()
                .onSubmit { Task { await model.confirmPassphrase() } }
                .accessibilityLabel("Passphrase of the SSH key")
            HStack(spacing: Tokens.Spacing.s) {
                Button("Save") { Task { await model.confirmPassphrase() } }
                    .buttonStyle(.primaryPill(busy: model.isBusy))
                Button("Cancel") { model.cancel() }
                    .buttonStyle(.secondaryPill)
                    .disabled(model.isBusy)
            }
        }
        .frame(maxWidth: PageLayout.columnMinWidth, alignment: .leading)
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
        panel.prompt = "Choose"
        panel.message = "Choose the private key, not the file that ends in .pub."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.choose(path: url.path) }
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
