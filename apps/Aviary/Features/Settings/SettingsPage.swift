import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

#if canImport(AppKit)
    import AppKit
#endif

/// The tabs of Settings.
enum SettingsTab: String, Hashable, Sendable, CaseIterable {
    case general, account, credentials, keys, network, desktop, browser, data, all

    var title: String {
        switch self {
        case .general: "General"
        case .account: "Account"
        case .credentials: "Credentials"
        case .keys: "Keys"
        case .network: "Network"
        case .desktop: "Claude Desktop"
        case .browser: "Browser"
        case .data: "Data"
        case .all: "All settings"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .account: "person.crop.circle"
        case .credentials: "person.badge.key"
        case .keys: "key"
        case .network: Tokens.Icons.Thing.network.symbol
        case .desktop: "desktopcomputer"
        case .browser: Tokens.Icons.Thing.browser.symbol
        case .data: "internaldrive"
        case .all: "list.bullet"
        }
    }
}

/// The Settings page: where the files are and what the model knows,
/// and since M6b the credentials. Since C64 the cards sit on tabs, in one column of at
/// most 720 points. It has no control for the network.
struct SettingsPage: View {
    let model: AppModel
    @State private var credentials: CredentialsGroups
    @State private var keys: KeysModel
    @State private var sshKey: SSHKeyModel
    @State private var tab: SettingsTab
    private let loginItem: any LoginItemControl
    private let defaults: UserDefaults
    /// The folder a path is written from as `~`.
    private let home: URL
    @State private var openAtLogin: Bool
    @State private var hideFromDock: Bool
    @State private var loginError: String?
    @State private var needsApproval: Bool
    @State private var clearRuns: ClearRunsModel
    @State private var desktop: ClaudeDesktopModel
    @State private var browserSignIns: BrowserSignInsModel
    @State private var allSettings: AllSettingsModel
    @State private var logMarks: LogMarksModel

    /// The login item and the defaults are parameters so that tests use a fake and a private
    /// suite; the app uses the live control and the standard defaults.
    init(
        model: AppModel, loginItem: any LoginItemControl = LiveLoginItemControl(),
        defaults: UserDefaults = .standard, tab: SettingsTab = .general,
        desktop: ClaudeDesktopModel? = nil, browserSignIns: BrowserSignInsModel? = nil,
        allSettings: AllSettingsModel? = nil, keys: KeysModel? = nil,
        home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) {
        self.model = model
        self.home = home
        _tab = State(initialValue: tab)
        self.loginItem = loginItem
        self.defaults = defaults
        _openAtLogin = State(initialValue: loginItem.isEnabled)
        _needsApproval = State(initialValue: loginItem.requiresApproval)
        _hideFromDock = State(initialValue: AppPresence.hideFromDock(in: defaults))
        // The live client answers the credential calls too; a fake of the tests may not.
        _credentials = State(
            initialValue: CredentialsGroups(client: model.changesClient as? any CredentialsClient))
        _sshKey = State(
            initialValue: SSHKeyModel(client: model.changesClient as? any SSHKeyClient))
        _keys = State(
            initialValue: keys
                ?? KeysModel(client: model.changesClient as? any CredentialsClient))

        // The program the connection runs is the one in this app.
        _desktop = State(
            initialValue: desktop
                ?? ClaudeDesktopModel(
                    setup: DesktopSSHSetup(home: NSHomeDirectory()),
                    client: model.changesClient as? any DesktopClient,
                    executable: Bundle.main.bundleURL
                        .appendingPathComponent("Contents/Helpers/aviary").path))
        // The kept sign-ins.
        _browserSignIns = State(
            initialValue: browserSignIns
                ?? BrowserSignInsModel(client: model.changesClient as? any BrowserSignInsClient))
        // Every policy or preference key, read only.
        _allSettings = State(
            initialValue: allSettings
                ?? AllSettingsModel(client: model.changesClient as? any ConfigKeysClient))
        // The marks of the sealed log, and the way on after a restore.
        _logMarks = State(
            initialValue: LogMarksModel(
                client: model.changesClient as? any LogMarksClient,
                authorizer: model.actionLock))
        // The same delete the Runs page uses, one run at a time. The app model's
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
        .onChange(of: model.account?.showsAccount == true, initial: true) { _, show in
            guard show else { return }
            tab = .account
            model.account?.showsAccount = false
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
            PageTitleRow("Settings")
            PillTabBar(
                tabs: SettingsTab.allCases.map {
                    PillTab(id: $0, title: $0.title, symbol: $0.symbol)
                },
                selection: $tab)
            VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) { section }
                .frame(maxWidth: SettingsLayout.columnWidth, alignment: .topLeading)
        }
        .pageColumn()
    }

    @ViewBuilder private var section: some View {
        switch tab {
        case .general: generalCards
        case .account:
            if let account = model.account {
                AccountSection(model: account)
            } else {
                SectionCard("Account") { EmptyNote(AllSettingsText.unavailable) }
            }
        case .credentials: CredentialsSection(groups: credentials)
        case .keys:
            SSHKeySection(model: sshKey)
            KeysSection(model: keys, projects: Array(Set(model.runs.map(\.projectId))))
        case .network:
            networkCard
            if let places = model.places { PlacesSection(model: places) }
        case .desktop:
            ClaudeDesktopSection(
                model: desktop, runs: model.runs,
                stop: { [model] id in await model.stop(run: id) })
        case .browser: BrowserSection(model: browserSignIns)
        case .data: dataTab
        case .all: AllSettingsSection(model: allSettings)
        }
    }

    @ViewBuilder private var generalCards: some View {
        SectionCard("General") {
            generalRows
        }
        PasswordSection(lock: model.actionLock)
        SectionCard("Files") {
            VStack(alignment: .leading, spacing: 0) {
                fileRow(
                    title: "config.yaml", path: model.configFilePath,
                    note: model.configFileExists ? nil : "Not created. Aviary uses its defaults.",
                    button: model.configFileExists ? "Open" : "Create and Open",
                    enabled: model.configFileExists || model.service.isRunning,
                    help: model.configFileExists ? nil : model.serviceAwayReason
                ) {
                    Task {
                        if !model.configFileExists {
                            guard await model.makeConfigFile() else { return }
                        }
                        open(model.configFilePath)
                    }
                }
                if let error = model.configFileError {
                    ResultLine(text: error, tone: .failure).padding(.bottom, Tokens.Spacing.s)
                }
                Divider().overlay(Color.av.separator)
                fileRow(
                    title: "Data folder", path: model.dataFolderPath, note: nil,
                    button: "Show in Finder", enabled: true
                ) { reveal(model.dataFolderPath) }
            }
        }
        SectionCard("About") {
            VStack(spacing: 0) {
                KeyValueTable(rows: [KeyValueRow(key: "App version", value: model.appVersion)])
                FactRow(key: "Background service") { serviceState }
                KeyValueTable(rows: serviceRows)
                FactRow(key: "Configuration folder") {
                    PathText(path: model.configRootPath, home: home, token: "textPrimary")
                }
                // The full text ships in the app as Contents/Resources/LICENSE.
                KeyValueTable(rows: [
                    KeyValueRow(key: "Licence", value: "Apache License 2.0 (Apache-2.0)")
                ])
            }
        }
    }

    @ViewBuilder private var dataTab: some View {
        DataSection(runs: model.runs, clear: clearRuns)
        LogMarksSection(log: logMarks)
        SectionCard("Storage") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                KeyValueTable(rows: storageRows)
                // The numbers are starting values, not settings. As sentences,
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

    /// The network has no setting here: each run has its own.
    private var networkCard: some View {
        SectionCard("Network") {
            EmptyNote(
                "Each run has its own network setting. You choose it in New Run, and change it in the Settings tab of the run. The defaults for new runs are listed under All settings.",
                actionTitle: "Show all settings"
            ) { tab = .all }
        }
    }

    // MARK: General

    private var generalRows: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Toggle(
                "Open at login",
                isOn: Binding(get: { openAtLogin }, set: { setOpenAtLogin($0) })
            )
            .toggleStyle(.aviaryRow)
            Toggle(
                "Hide from the Dock when no window is open",
                isOn: Binding(
                    get: { hideFromDock },
                    set: { value in
                        hideFromDock = value
                        defaults.set(value, forKey: AppPresence.hideFromDockKey)
                    })
            )
            .toggleStyle(.aviaryRow)
            if let message = loginMessage {
                HStack(spacing: Tokens.Spacing.m) {
                    // The outcome of the switch as one result line.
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
                value: model.freeDiskBytes.map { Formatting.byteSize($0) } ?? "Not known")
        ]
    }

    static let storageLimits = [
        "Build limit: a build does not start below the base image size plus 5 GB free.",
        "Run limit: a run does not start below 5 GB free.",
        "Pause limit: running VMs are paused below 2 GB free.",
    ]

    /// The state of the service as an icon and a word.
    private var serviceState: some View {
        let running = model.daemonInfo != nil
        return HStack(spacing: Tokens.Spacing.s) {
            LineIcon(running ? "checkmark.circle" : Tokens.Icons.State.failed.symbol)
                .foregroundStyle(running ? Color.av.stateRunning : Color.av.degraded)
                .accessibilityHidden(true)
            Text(running ? "Running" : "Not running")
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
        }
        .fixedSize()
    }

    private var serviceRows: [KeyValueRow] {
        [
            KeyValueRow(
                key: "Service version", value: model.daemonInfo?.daemonVersion ?? "Not known"),
            KeyValueRow(
                key: "Protocol version",
                value: model.daemonInfo.map { String($0.protocolVersion) } ?? "Not known"),
        ]
    }

    // MARK: Pieces

    private func fileRow(
        title: String, path: String, note: String?, button: String, enabled: Bool,
        help: String? = nil, action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: Tokens.Spacing.l) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(title).avStyle("body").foregroundStyle(Color.av.textPrimary)
                PathText(path: path, home: home)
                if let note {
                    Text(note).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(button, action: action)
                .buttonStyle(.secondaryPill)
                .fixedSize()
                .disabled(!enabled)
                .help(help ?? "")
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
