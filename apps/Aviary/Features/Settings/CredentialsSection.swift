import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Credentials tab of Settings (plan M6b task 1, wave 14 ruling N9; C64, points 9 and 22):
/// one collapsible group per catalog agent. A group's header names the agent, says whether it
/// is connected, and offers "Connect" or "Disconnect". Inside are the rows of the agent's sign-in
/// ways. The secret field has no echo and is cleared by the model after every save.
struct CredentialsSection: View {
    let groups: CredentialsGroups
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        SectionCard("Credentials") {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                ForEach(groups.groups) { group in
                    CredentialsAgentGroup(groups: groups, group: group)
                }
            }
        }
        .task { await groups.refresh() }
        // The field's own String copy cannot be wiped, so do not keep a typed token around when
        // the person leaves the page or the app.
        .onDisappear { discardForms() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { discardForms() }
        }
    }

    private func discardForms() {
        for group in groups.groups { group.model.discardForm() }
    }
}

/// One agent's group: a header with the agent, its state and "Connect" or "Disconnect", and,
/// while open, the agent's sign-in ways. "Disconnect" asks first and then removes the stored
/// sign-in of the way runs take, the same removal as "Sign out".
struct CredentialsAgentGroup: View {
    let groups: CredentialsGroups
    let group: CredentialsGroups.Group
    @State private var signIn: SignInSetupModel

    init(groups: CredentialsGroups, group: CredentialsGroups.Group) {
        self.groups = groups
        self.group = group
        _signIn = State(
            initialValue: SignInSetupModel(host: LiveSignInHostCommand(), sink: group.model))
    }

    private var model: CredentialsModel { group.model }
    private var open: Bool { groups.isOpen(group.id) }
    private var name: String { group.agent.title }
    /// The header holds the question of a "Disconnect".
    private var asking: Bool { !open && model.pendingRemoval != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            header
            if asking { question }
            if open {
                SignInWayRows(model: model, signIn: signIn)
            }
        }
        .padding(Tokens.Spacing.m)
        .background(
            Color.av.bgRaised,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Button {
                groups.setOpen(group.id, !open)
            } label: {
                HStack(spacing: Tokens.Spacing.s) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .foregroundStyle(Color.av.textSecondary)
                        .accessibilityHidden(true)
                    Text(name).avStyle("bodyStrong").foregroundStyle(Color.av.textPrimary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(name)
            .accessibilityValue(open ? "Open" : "Closed")
            .accessibilityHint(open ? "Hides the sign-in ways" : "Shows the sign-in ways")
            if model.isConnected {
                StateBadge("Connected", tone: Color.av.stateCompleted)
            } else {
                StateBadge("Not connected", tone: Color.av.textSecondary)
            }
            Spacer(minLength: Tokens.Spacing.m)
            if !asking {
                if model.isConnected {
                    Button("Disconnect") { disconnect() }
                        .buttonStyle(.destructivePill)
                        .disabled(model.isBusy || model.currentWay?.state == .empty)
                        .accessibilityLabel("Disconnect \(name)")
                } else if !open {
                    Button("Connect") { groups.setOpen(group.id, true) }
                        .buttonStyle(.secondaryPill)
                        .accessibilityLabel("Connect \(name)")
                }
            }
        }
        .frame(minHeight: Tokens.RowHeight.tableRow)
    }

    /// The one question before a "Disconnect".
    private var question: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text("Disconnect \(name)? Aviary removes its stored sign-in.")
                .avStyle("caption").foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Tokens.Spacing.s)
            Button("Disconnect") { Task { await model.confirmRemove() } }
                .buttonStyle(.destructivePill(busy: model.isBusy))
                .accessibilityLabel("Confirm: disconnect \(name)")
            Button("Cancel") { model.cancelRemove() }
                .buttonStyle(.secondaryPill)
                .disabled(model.isBusy)
        }
    }

    /// Closes the group so the question shows once, in the header, then asks.
    private func disconnect() {
        model.openWay(nil)
        signIn.cancel()
        groups.setOpen(group.id, false)
        model.askDisconnect()
    }
}

/// The rows of the agent's sign-in ways, in the definition's order. Settings and the Setup window
/// both show them. Premium plan A3: one flow per way. "Sign in" runs the way's command in a
/// terminal with one "Cancel" button; the token it prints is stored at once, the terminal closes
/// and the row reads "Signed in with" the way, with one "Sign out" button. The paste field is
/// behind the link "Paste a token instead" and is never open together with the terminal.
struct SignInWayRows: View {
    let model: CredentialsModel
    let signIn: SignInSetupModel
    /// The id of the way whose sign-in (terminal, store call or result) is shown, or nil.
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
                // A failed sign-in shows its sentence in its row; it is not repeated here.
                if let text = model.errorText,
                    terminalWayId == nil || signIn.state != .failed(text)
                {
                    ResultLine(text: text, tone: model.errorTone.resultLineTone)
                }
                // G9: one line after a save, link or removal that worked.
                if let text = model.successText {
                    ResultLine(text: text, tone: .success)
                }
            }
        }
        // Opening a paste form closes the terminal.
        .onChange(of: model.way?.id) { _, next in
            if next != nil { closeTerminal() }
        }
        .onDisappear { closeTerminal() }
    }

    // MARK: State

    private func isCommand(_ way: SignInWay) -> Bool { SignInSetupModel.canRun(way) }

    /// The way links to a sign-in another program keeps on this Mac.
    private func isLink(_ way: SignInWay) -> Bool {
        way.setup.isLink
    }

    /// The terminal is open or its token is being stored.
    private func signInActive(_ way: SignInWay) -> Bool {
        guard terminalWayId == way.id else { return false }
        switch signIn.state {
        case .idle, .running, .storing: return true
        case .stored, .ended, .endedWithoutStoring, .failed: return false
        }
    }

    /// The run ended without a token or failed: its row offers "Try again".
    private func signInEndedWithoutSuccess(_ way: SignInWay) -> Bool {
        guard terminalWayId == way.id else { return false }
        switch signIn.state {
        case .ended, .endedWithoutStoring, .failed: return true
        case .idle, .running, .storing, .stored: return false
        }
    }

    private func stateLine(_ way: SignInWay) -> String {
        way.state == .stored ? "Signed in with \(way.title)." : CredentialsModel.stateText(way)
    }

    // MARK: Pieces

    @ViewBuilder private func row(_ way: SignInWay) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.l) {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    HStack(spacing: Tokens.Spacing.s) {
                        Text(way.title).avStyle("body").foregroundStyle(Color.av.textPrimary)
                        stateChip(way)
                        if model.currentWayId == way.id {
                            Text("Used by default").avStyle("caption")
                                .foregroundStyle(Color.av.textSecondary)
                        }
                    }
                    if let hint = way.hint {
                        Text(hint).avStyle("caption").foregroundStyle(Color.av.textSecondary)
                    }
                    Text(stateLine(way)).avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
                Spacer(minLength: Tokens.Spacing.m)
                actions(way)
            }
            .frame(minHeight: Tokens.RowHeight.tableRow)
            if terminalWayId == way.id { signInArea(way) }
            if isLink(way) {
                linkArea(way)
            } else if model.way?.id == way.id {
                form(way)
            } else if isCommand(way), way.state != .stored, !signInActive(way) {
                Button("Paste a token instead") { openPaste(way) }
                    .buttonStyle(.chip(selected: false))
                    .disabled(model.isBusy)
                    .accessibilityLabel("Paste a token for \(way.title) instead")
            }
        }
        // Each way is a row card; it takes no click of its own, so it does not light up.
        .rowCardFrame(interactive: false)
        .background(
            Color.av.bgRaised,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous))
    }

    /// The way's state as a chip; the line under the title says it in full.
    private func stateChip(_ way: SignInWay) -> some View {
        switch way.state {
        case .stored: StateBadge("Stored", tone: Color.av.stateCompleted)
        case .storedInOldSlot: StateBadge("Old slot", tone: Color.av.degraded)
        case .empty: StateBadge("Not set", tone: Color.av.textSecondary)
        }
    }

    @ViewBuilder private func actions(_ way: SignInWay) -> some View {
        if model.pendingRemovalWay?.id == way.id {
            if way.state == .stored {
                note("Sign out of \(way.title)?")
                Button("Sign out") { Task { await model.confirmRemove() } }
                    .buttonStyle(.destructivePill(busy: model.isBusy))
                    .accessibilityLabel("Confirm the sign-out of \(way.title)")
            } else {
                note("Remove the secret in the old slot \(way.credential)?")
                Button("Remove") { Task { await model.confirmRemove() } }
                    .buttonStyle(.destructivePill(busy: model.isBusy))
            }
            Button("Cancel") { model.cancelRemove() }
                .buttonStyle(.secondaryPill)
                .disabled(model.isBusy)
        } else if signInActive(way) || model.way?.id == way.id {
            // The terminal has its one "Cancel" button, the paste form its "Save" and "Cancel".
            EmptyView()
        } else if way.state == .stored {
            Button("Sign out") { model.askRemove(way: way) }
                .buttonStyle(.destructivePill)
                .disabled(model.isBusy)
                .accessibilityLabel("Sign out of \(way.title)")
        } else {
            if model.linkingWayId == way.id {
                // G9: the button turns busy and the sentence says what it does.
                HStack(spacing: Tokens.Spacing.s) {
                    note("Reading the sign-in.")
                    Button("Use this sign-in") {}
                        .buttonStyle(.secondaryPill(busy: true))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Reading the sign-in of \(way.title)")
            } else if isLink(way) {
                // No paste field: the daemon reads the sign-in this Mac keeps (ruling G5).
                Button("Use this sign-in") { Task { await model.link(way) } }
                    .buttonStyle(.secondaryPill)
                    .disabled(model.isBusy)
                    .accessibilityLabel("Use the sign-in of \(way.title)")
            } else if !signInEndedWithoutSuccess(way) {
                if case .hostCommand(let argv, _) = way.setup {
                    Button("Sign in") { startSignIn(way) }
                        .buttonStyle(.secondaryPill)
                        .disabled(model.isBusy)
                        .help("Runs \(argv.joined(separator: " ")) in a terminal here.")
                        .accessibilityLabel("Sign in with \(way.title)")
                } else {
                    Button(way.state == .empty ? "Set" : "Change") { model.openWay(way) }
                        .buttonStyle(.secondaryPill)
                        .disabled(model.isBusy)
                }
            }
            if way.state == .storedInOldSlot {
                Button("Remove") { model.askRemove(way: way) }
                    .buttonStyle(.destructivePill)
                    .disabled(model.isBusy)
            }
        }
    }

    /// The terminal while the command runs, then the store call, then its result.
    @ViewBuilder private func signInArea(_ way: SignInWay) -> some View {
        switch signIn.state {
        case .idle, .running:
            SignInTerminal(model: signIn, way: way, onCancel: { terminalWayId = nil })
                .id(runCount)
        case .storing:
            LoadingStateView(sentence: "Storing the sign-in.")
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Storing the sign-in")
        case .stored:
            // The row's own line says so once the list is refreshed.
            if way.state != .stored {
                ResultLine(text: "Signed in with \(way.title).", tone: .success)
            }
        case .ended:
            retry(way, "No token was read.")
        case .endedWithoutStoring(let code):
            retry(way, "The command ended with status \(code). No token was stored.")
        case .failed(let text):
            retry(way, text)
        }
    }

    /// Under a link way: the daemon's note in the warning style, and before the first use the
    /// line about macOS's question.
    @ViewBuilder private func linkArea(_ way: SignInWay) -> some View {
        if let text = model.note(of: way.id) {
            Label {
                Text(text).avStyle("caption").foregroundStyle(Color.av.textPrimary)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(Color.av.degraded)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Warning: \(text)")
        }
        // Only a Keychain item makes macOS ask; a sign-in file (F4) is read without a prompt.
        if way.state != .stored, case .hostKeychain = way.setup {
            note("macOS may ask once to let Aviary read this item.")
        }
    }

    private func retry(_ way: SignInWay, _ text: String) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            ResultLine(text: text, tone: .failure)
            Button("Try again") { startSignIn(way) }
                .buttonStyle(.secondaryPill)
                .disabled(model.isBusy)
                .accessibilityLabel("Try the sign-in with \(way.title) again")
        }
    }

    @ViewBuilder private func form(_ way: SignInWay) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            note(isCommand(way) ? "Paste the token the command printed." : "Paste the secret.")
            @Bindable var bound = model
            SecureField("Secret", text: $bound.secret)
                .aviaryField()
                .frame(maxWidth: PageLayout.columnMinWidth)
                .accessibilityLabel("Secret for \(way.title)")
            HStack(spacing: Tokens.Spacing.s) {
                Button("Save") { Task { await model.save() } }
                    .buttonStyle(.primaryPill(busy: model.isBusy))
                Button("Cancel") { model.openWay(nil) }
                    .buttonStyle(.secondaryPill)
                    .disabled(model.isBusy)
            }
        }
    }

    /// Opens the terminal of `way`: the paste form closes and an earlier run is ended first.
    private func startSignIn(_ way: SignInWay) {
        model.openWay(nil)
        signIn.cancel()
        runCount += 1
        terminalWayId = way.id
    }

    /// Opens the paste form of `way`; the terminal closes (the change of `model.way` does it).
    private func openPaste(_ way: SignInWay) {
        closeTerminal()
        model.openWay(way)
    }

    private func closeTerminal() {
        terminalWayId = nil
        signIn.cancel()
    }

    private func note(_ text: String) -> some View {
        Text(text).avStyle("caption").foregroundStyle(Color.av.textSecondary)
    }
}
