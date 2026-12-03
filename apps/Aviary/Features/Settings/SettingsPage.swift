import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif

/// The Settings page (plan M6, S13): where the files are and what the model knows, and since
/// M6b the credentials. It has no control for the network.
struct SettingsPage: View {
    let model: AppModel
    @State private var credentials: CredentialsModel
    private let loginItem: any LoginItemControl
    private let defaults: UserDefaults
    @State private var openAtLogin: Bool
    @State private var hideFromDock: Bool
    @State private var loginError: String?
    @State private var needsApproval: Bool

    /// The login item and the defaults are parameters so that tests use a fake and a private
    /// suite; the app uses the live control and the standard defaults.
    init(
        model: AppModel, loginItem: any LoginItemControl = LiveLoginItemControl(),
        defaults: UserDefaults = .standard
    ) {
        self.model = model
        self.loginItem = loginItem
        self.defaults = defaults
        _openAtLogin = State(initialValue: loginItem.isEnabled)
        _needsApproval = State(initialValue: loginItem.requiresApproval)
        _hideFromDock = State(initialValue: AppPresence.hideFromDock(in: defaults))
        // The live client answers the credential calls too; a fake of the tests may not.
        _credentials = State(
            initialValue: CredentialsModel(client: model.changesClient as? any CredentialsClient))
    }

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            PageHeader(title: "Settings")
            group("General") {
                generalRows
            }
            group("Files") {
                fileRow(
                    title: "config.yaml", path: model.configFilePath,
                    note: model.configFileExists ? nil : "Not created yet",
                    button: "Open", enabled: model.configFileExists
                ) { open(model.configFilePath) }
                fileRow(
                    title: "Data folder", path: model.dataFolderPath, note: nil,
                    button: "Show in Finder", enabled: true
                ) { reveal(model.dataFolderPath) }
            }
            CredentialsSection(model: credentials)
            group("Storage") {
                KeyValueTable(rows: storageRows)
            }
            group("About") {
                KeyValueTable(rows: aboutRows)
            }
            Text("Network settings arrive with a later step.")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: General

    private var generalRows: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Toggle(
                "Open at login",
                isOn: Binding(get: { openAtLogin }, set: { setOpenAtLogin($0) })
            )
            Toggle(
                "Hide from the Dock when no window is open",
                isOn: Binding(
                    get: { hideFromDock },
                    set: { value in
                        hideFromDock = value
                        defaults.set(value, forKey: AppPresence.hideFromDockKey)
                    })
            )
            if let message = loginMessage {
                HStack(spacing: Tokens.Spacing.m) {
                    Text(message).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                    Button("Open Login Items Settings") {
                        LiveLoginItemControl.openSystemSettings()
                    }
                    .controlSize(.small)
                }
            }
        }
        .frame(minHeight: Tokens.RowHeight.tableRow)
        .padding(.vertical, Tokens.Spacing.xs)
    }

    /// One line when the login item failed or waits for approval.
    private var loginMessage: String? {
        if let loginError { return "Open at login failed: \(loginError)" }
        if needsApproval { return "Approve Aviary in Login Items settings to open it at login." }
        return nil
    }

    private func setOpenAtLogin(_ on: Bool) {
        do {
            try loginItem.setEnabled(on)
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        openAtLogin = loginItem.isEnabled
        needsApproval = loginItem.requiresApproval
        // A pending approval counts as on: the person asked for it.
        if on, needsApproval { openAtLogin = true }
        defaults.set(openAtLogin, forKey: AppPresence.openAtLoginKey)
    }

    // MARK: Rows

    private var storageRows: [KeyValueRow] {
        [
            KeyValueRow(
                key: "Free space",
                value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Unknown"),
            // ADR 0007. The numbers are starting values, not settings.
            KeyValueRow(
                key: "Build limit",
                value: "A build does not start below the base image size plus 5 GB free."),
            KeyValueRow(key: "Run limit", value: "A run does not start below 5 GB free."),
            KeyValueRow(
                key: "Pause limit", value: "Running VMs are paused below 2 GB free."),
        ]
    }

    private var aboutRows: [KeyValueRow] {
        [
            KeyValueRow(key: "App version", value: model.appVersion),
            KeyValueRow(
                key: "Service version", value: model.daemonInfo?.daemonVersion ?? "Not running"),
            KeyValueRow(
                key: "Protocol version",
                value: model.daemonInfo.map { String($0.protocolVersion) } ?? "Not running"),
            KeyValueRow(
                key: "Configuration folder", value: model.configRootPath, monospaced: true),
        ]
    }

    // MARK: Pieces

    private func group<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(title).avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.horizontal, Tokens.Spacing.l)
                .padding(.vertical, Tokens.Spacing.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        }
    }

    private func fileRow(
        title: String, path: String, note: String?, button: String, enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: Tokens.Spacing.l) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).avStyle("body").foregroundStyle(Color.av.textPrimary)
                Text(path).avStyle("mono").foregroundStyle(Color.av.textSecondary)
                    .textSelection(.enabled)
                if let note {
                    Text(note).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                }
            }
            Spacer(minLength: Tokens.Spacing.m)
            Button(button, action: action).disabled(!enabled)
        }
        .frame(minHeight: Tokens.RowHeight.tableRow)
        .padding(.vertical, Tokens.Spacing.xs)
    }

    private func open(_ path: String) {
        #if canImport(AppKit)
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        #endif
    }

    private func reveal(_ path: String) {
        #if canImport(AppKit)
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        #endif
    }
}
