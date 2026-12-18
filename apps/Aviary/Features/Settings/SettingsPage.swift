import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif

/// The tabs of Settings (C64, point 9).
enum SettingsTab: String, Hashable, Sendable, CaseIterable {
    case general, credentials, network, desktop, data

    var title: String {
        switch self {
        case .general: "General"
        case .credentials: "Credentials"
        case .network: "Network"
        case .desktop: "Claude Desktop"
        case .data: "Data"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .credentials: "key"
        case .network: "network"
        case .desktop: "desktopcomputer"
        case .data: "internaldrive"
        }
    }
}

/// The Settings page (plan M6, S13; ruling G4): where the files are and what the model knows,
/// and since M6b the credentials. Since C64 (point 9) the cards sit on four tabs: General,
/// Credentials (one group per agent), Network and Data. It has no control for the network.
struct SettingsPage: View {
    let model: AppModel
    @State private var credentials: CredentialsGroups
    @State private var tab: SettingsTab
    private let loginItem: any LoginItemControl
    private let defaults: UserDefaults
    @State private var openAtLogin: Bool
    @State private var hideFromDock: Bool
    @State private var loginError: String?
    @State private var needsApproval: Bool
    @State private var clearRuns: ClearRunsModel
    @State private var desktop: ClaudeDesktopModel

    /// The login item and the defaults are parameters so that tests use a fake and a private
    /// suite; the app uses the live control and the standard defaults.
    init(
        model: AppModel, loginItem: any LoginItemControl = LiveLoginItemControl(),
        defaults: UserDefaults = .standard, tab: SettingsTab = .general,
        desktop: ClaudeDesktopModel? = nil
    ) {
        self.model = model
        _tab = State(initialValue: tab)
        self.loginItem = loginItem
        self.defaults = defaults
        _openAtLogin = State(initialValue: loginItem.isEnabled)
        _needsApproval = State(initialValue: loginItem.requiresApproval)
        _hideFromDock = State(initialValue: AppPresence.hideFromDock(in: defaults))
        // The live client answers the credential calls too; a fake of the tests may not.
        _credentials = State(
            initialValue: CredentialsGroups(client: model.changesClient as? any CredentialsClient))

        // Desktop SSH plan, D8: the program the connection runs is the one in this app.
        _desktop = State(
            initialValue: desktop
                ?? ClaudeDesktopModel(
                    setup: DesktopSSHSetup(home: NSHomeDirectory()),
                    client: model.changesClient as? any DesktopClient,
                    executable: Bundle.main.bundleURL
                        .appendingPathComponent("Contents/Helpers/aviary").path))
        // Ruling H6: the same delete the Runs page uses, one run at a time. The app model's
        // delete reports a refusal in `actionError`; it becomes the failure's text.
        _clearRuns = State(
            initialValue: ClearRunsModel(
                delete: { [model] id in
                    guard await model.delete(run: id) else {
                        throw ClearRunsFailure(model.actionError ?? "The run was not deleted.")
                    }
                },
                refresh: { [model] in await model.refresh() }))
    }

    var body: some View {
        // No scroll view while the page fits: the render tests cannot draw one.
        ViewThatFits(in: .vertical) {
            content.frame(maxHeight: .infinity, alignment: .top)
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Settings", subtitle: "Aviary \(model.appVersion)")
                .padding(.bottom, Tokens.Spacing.s)
            PillTabBar(
                tabs: SettingsTab.allCases.map {
                    PillTab(id: $0, title: $0.title, symbol: $0.symbol)
                },
                selection: $tab)
            switch tab {
            case .general: generalTab
            case .credentials: CredentialsSection(groups: credentials)
            case .network:
                Text("Network settings arrive with a later step.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            case .desktop:
                ClaudeDesktopSection(
                    model: desktop, runs: model.runs,
                    stop: { [model] id in await model.stop(run: id) })
            case .data: dataTab
            }
        }
        .pageColumn()
    }

    @ViewBuilder private var generalTab: some View {
        StatTileRow(tiles)
        // The cards share a row when the window is wide (owner's request, 7 December 2026).
        LazyVGrid(
            columns: [
                GridItem(.adaptive(minimum: 400), spacing: Tokens.Spacing.cardGap, alignment: .top)
            ],
            alignment: .leading, spacing: Tokens.Spacing.cardGap
        ) {
            generalCards
        }
    }

    @ViewBuilder private var generalCards: some View {
        SectionCard("General") {
            generalRows
        }
        SectionCard("Files") {
            VStack(alignment: .leading, spacing: 0) {
                fileRow(
                    title: "config.yaml", path: model.configFilePath,
                    note: model.configFileExists ? nil : "Not created yet",
                    button: "Open", enabled: model.configFileExists
                ) { open(model.configFilePath) }
                Divider().overlay(Color.av.separator)
                fileRow(
                    title: "Data folder", path: model.dataFolderPath, note: nil,
                    button: "Show in Finder", enabled: true
                ) { reveal(model.dataFolderPath) }
            }
        }
        SectionCard("About") {
            KeyValueTable(rows: aboutRows)
        }
    }

    @ViewBuilder private var dataTab: some View {
        DataSection(runs: model.runs, clear: clearRuns)
        SectionCard("Storage") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                KeyValueTable(rows: storageRows)
                // ADR 0007. The numbers are starting values, not settings. As sentences,
                // so they wrap at the window's smallest width.
                ForEach(Self.storageLimits, id: \.self) { line in
                    Text(line)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// The numbers first (ruling G4): the service, free disk and whether the configuration file
    /// exists.
    private var tiles: [StatTileItem] {
        [
            StatTileItem(
                "Background service", value: model.daemonInfo == nil ? "Not running" : "Running",
                detail: model.daemonInfo.map { "Version \($0.daemonVersion)" },
                tone: model.daemonInfo == nil ? Color.av.degraded : Color.av.stateRunning),
            StatTileItem(
                "Free disk", value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Unknown"
            ),
            StatTileItem(
                "config.yaml", value: model.configFileExists ? "Created" : "Not created",
                detail: model.configFileExists ? nil : "Aviary uses its defaults"),
        ]
    }

    // MARK: General

    private var generalRows: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Toggle(
                "Open at login",
                isOn: Binding(get: { openAtLogin }, set: { setOpenAtLogin($0) })
            )
            .toggleStyle(.aviary)
            Toggle(
                "Hide from the Dock when no window is open",
                isOn: Binding(
                    get: { hideFromDock },
                    set: { value in
                        hideFromDock = value
                        defaults.set(value, forKey: AppPresence.hideFromDockKey)
                    })
            )
            .toggleStyle(.aviary)
            if let message = loginMessage {
                HStack(spacing: Tokens.Spacing.m) {
                    // G9: the outcome of the switch as one result line.
                    ResultLine(text: message, tone: loginError == nil ? .neutral : .failure)
                    Button("Open Login Items Settings") {
                        LiveLoginItemControl.openSystemSettings()
                    }
                    .buttonStyle(.secondaryPill)
                }
            }
        }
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
            loginError = ErrorText.plain(error)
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
                value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Unknown")
        ]
    }

    static let storageLimits = [
        "Build limit: a build does not start below the base image size plus 5 GB free.",
        "Run limit: a run does not start below 5 GB free.",
        "Pause limit: running VMs are paused below 2 GB free.",
    ]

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

    private func fileRow(
        title: String, path: String, note: String?, button: String, enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: Tokens.Spacing.l) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(title).avStyle("body").foregroundStyle(Color.av.textPrimary)
                Text(path).avStyle("mono").foregroundStyle(Color.av.textSecondary)
                    .textSelection(.enabled)
                if let note {
                    Text(note).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                }
            }
            Spacer(minLength: Tokens.Spacing.m)
            Button(button, action: action)
                .buttonStyle(.secondaryPill)
                .disabled(!enabled)
        }
        .frame(minHeight: Tokens.RowHeight.tableRow)
        .padding(.vertical, Tokens.Spacing.s)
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
