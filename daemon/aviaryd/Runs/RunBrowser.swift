import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization

/// The agent browser of one run. Everything here comes from the
/// run's VM and is untrusted: the decoder has checked every field and limit, the picture is
/// kept as bytes and never decoded, and only the latest picture is kept, so a fast guest cannot
/// fill the Mac's memory. Browser frames never enter the run's inbox. Posts come from the
/// relay; reads from the coordinator.
final class RunBrowser: Sendable {
    /// The latest picture, numbered by the daemon.
    struct Picture: Equatable {
        var seq: Int
        var target: String
        var width: Int
        var height: Int
        var jpeg: [UInt8]
    }

    struct Snapshot: Equatable {
        var connected: Bool
        var tabs: BrowserTabs?
        var focus: BrowserFocus?
        var dialog: BrowserDialog?
        var downloads: [BrowserDownload]
        var locked: Bool
        var frameSeq: Int
        var fileChooser: BrowserFileChooser? = nil
        var auth: BrowserAuthRequest? = nil
        var selection: BrowserSelectionRow? = nil
    }

    /// The prompts the person answers once.
    enum PromptKind: String, Sendable {
        case fileChooser, auth
    }

    /// How many answered prompt ids are kept, so a late answer gets "already
    /// answered".
    static let answeredKept = 256

    /// How many file choosers and sign-in requests the daemon keeps open at
    /// once; past it the oldest goes. The guest keeps at most 64.
    static let promptsKept = 64

    /// How long a guest's `browserSelection` may take to answer the person's
    /// `copySelection`.
    static let selectionWait: EpochMicroseconds = 5_000_000

    /// The most `Input.*` steps of one actor a second that reach the trace. The rest become one summary step a second. Every other step is kept.
    static let inputStepsPerSecond = 50
    /// The most steps other than `Input.*` of one actor a second that reach the
    /// trace. Each actor has its own budget, so the agent's volume never drops
    /// the person's steps. The rest become one summary step a second with
    /// their count and method names, under the actor whose steps it counts.
    static let otherStepsPerSecond = 200
    /// The person's steps that are never dropped or summarised: the
    /// person cannot make them fast, and each one must stand in the trace on its own.
    static let personStepsAlwaysKept: Set<String> = [
        "lock taken", "lock released", secretTyped, "sign-in answered", "file chooser answered",
        "download moved",
    ]
    /// The most writes to the guest under way at once for one run.
    static let maxWritesInFlight = 8
    /// The most steps that wait for the database. More are
    /// counted and reported in one `gap` event.
    static let pendingSteps = 1024

    /// The CDP methods a step may name: the browser commands, `Page.navigate`,
    /// every `Target.*`, `Runtime.evaluate`, and `secret typed`. Any other method is
    /// stored as `other`, without a detail.
    static let knownMethods: Set<String> = [
        "Page.navigate", "Page.reload", "Page.navigateToHistoryEntry",
        "Page.handleJavaScriptDialog", "DOM.setFileInputFiles", "Runtime.evaluate",
        "Runtime.callFunctionOn", secretTyped, heldTimedOut, heldRefused, heldReleased,
        stepsDropped, lockGivenBack,
        // Script commands held by the lock, and the
        // guest's steps for requests and sign-ins let on at a release. The script methods keep
        // the guest's detail through `scriptDetail`.
        "Runtime.compileScript", "Runtime.runScript", "Aviary.lockContinuedRequests",
        "Aviary.lockContinuedAuth", "Aviary.lockSkippedPauses",
    ]
    static let otherMethod = "other"
    /// The guest's step for an agent command the person's lock held until its wait ran out. Its detail is the held method.
    static let heldTimedOut = "Aviary.heldTimedOut"
    /// The guest's steps for an agent command refused because too many wait, for the held
    /// commands sent on at a release (detail: their count), and for steps it had to drop.
    static let heldRefused = "Aviary.heldRefused"
    static let heldReleased = "Aviary.heldReleased"
    static let stepsDropped = "Aviary.stepsDropped"
    /// The step the daemon writes when the guest gave the lock back on its own. Its detail is the guest's reason.
    static let lockGivenBack = "Aviary.lockGivenBack"
    static let secretTyped = "secret typed"

    private struct Budget {
        var windowStart: EpochMicroseconds = 0
        var count = 0
        var dropped = 0
        /// The methods of the dropped steps (from `knownMethods`, else `other`). Used by the
        /// budget of the steps other than `Input.*` only.
        var methods: Set<String> = []
    }

    private struct State {
        var tabs: BrowserTabs?
        var focus: BrowserFocus?
        var dialog: BrowserDialog?
        var downloads: [BrowserDownload] = []
        var picture: Picture?
        var sequence = 0
        var locked = false
        /// The person's Take control the lock belongs to.
        var lockEpoch = 0
        var lockObserver: (@Sendable (Bool) -> Void)?
        var connection: (any GuestConnection)?
        var reader: Task<String?, Never>?
        /// Numbers the connections, so a reader that ends clears only its own.
        var generation = 0
        var closed = false
        var budgets: [BrowserStep.Actor: Budget] = [:]
        /// The budgets of the steps other than `Input.*`, one for each actor.
        var stepBudgets: [BrowserStep.Actor: Budget] = [:]
        var writes = 0
        var writer: Task<Void, Never>?
        /// Steps dropped because the database writer fell behind.
        var unwritten = 0
        /// The open file choosers and sign-in requests, oldest first, each with the URL of its
        /// page when it came, so a page that navigates or closes ends them.
        var choosers: [Open<BrowserFileChooser>] = []
        var auths: [Open<BrowserAuthRequest>] = []
        var selection: BrowserSelectionRow?
        var selectionSeq = 0
        /// Console rows the app has not taken yet, oldest first, at most
        /// `BrowserConsoleRow.kept`. Never written to the trace.
        var console: [BrowserConsoleRow] = []
        var consoleSeq = 0
        /// The person's `copySelection` that waits for its answer: one at a time.
        var selectionAsked: (target: String, until: EpochMicroseconds)?
        /// A selection no one asked for was logged once already.
        var strayLogged = false
        var log: (@Sendable (String) -> Void)?
        /// The prompts answered already, as "kind:id", oldest first.
        var answered: [String] = []
    }

    /// A prompt that waits for the person, and the URL of its page when it came.
    struct Open<Prompt: Sendable>: Sendable {
        var prompt: Prompt
        var url: String?
    }

    private let state = Mutex(State())
    private let steps: AsyncStream<BrowserStep>
    private let sink: AsyncStream<BrowserStep>.Continuation

    init() {
        (steps, sink) = AsyncStream.makeStream(
            of: BrowserStep.self, bufferingPolicy: .bufferingOldest(Self.pendingSteps))
    }

    // MARK: From the guest

    /// Keeps one message of the guest. Returns the trace steps it gives: the step of a
    /// `browserEvent`, and the summary of input steps dropped in a second that has passed.
    func receive(_ message: GuestBrowserMessage, at now: EpochMicroseconds) -> [BrowserStep] {
        let (out, observer) = state.withLock { s -> ([BrowserStep], LockObserver?) in
            var out = Self.flushBudgets(now, &s)
            var observer: LockObserver?
            switch message {
            case .tabs(let tabs):
                s.tabs = tabs
                Self.expirePrompts(&s)
            case .frame(let picture):
                s.sequence += 1
                s.picture = Picture(
                    seq: s.sequence, target: picture.target, width: picture.width,
                    height: picture.height, jpeg: picture.body)
            case .focus(let focus):
                s.focus = focus.kind == .none ? nil : focus
            case .dialog(let dialog):
                s.dialog = dialog
            case .downloads(let downloads):
                s.downloads = downloads
            case .event(let event):
                guard let step = Self.step(event) else { break }
                out += Self.admit(step, now, &s)
            case .fileChooser(let chooser):
                // A chooser the guest tells of again (a refused answer) is open again.
                s.answered.removeAll { $0 == Self.key(.fileChooser, chooser.id) }
                s.choosers.removeAll { $0.prompt.id == chooser.id }
                s.choosers.append(Open(prompt: chooser, url: Self.url(of: chooser.target, s.tabs)))
                Self.capPrompts(&s)
            case .auth(let auth):
                s.answered.removeAll { $0 == Self.key(.auth, auth.id) }
                s.auths.removeAll { $0.prompt.id == auth.id }
                s.auths.append(Open(prompt: auth, url: Self.url(of: auth.target, s.tabs)))
                Self.capPrompts(&s)
            case .selection(let selection):
                // Only the answer to the person's own copySelection, on that page and in
                // time, is kept: the guest cannot put text on the Mac's clipboard.
                guard let asked = s.selectionAsked, asked.target == selection.target,
                    now <= asked.until
                else {
                    if !s.strayLogged {
                        s.strayLogged = true
                        s.log?("The run's browser sent a selection no one asked for; dropped.")
                    }
                    break
                }
                s.selectionAsked = nil
                s.selectionSeq += 1
                s.selection = BrowserSelectionRow(
                    seq: s.selectionSeq, target: selection.target,
                    text: browserTextWithoutFormat(selection.text, multiLine: true))
            case .console(let message):
                s.consoleSeq += 1
                s.console.append(
                    BrowserConsoleRow(
                        seq: s.consoleSeq, target: message.target, level: message.level.rawValue,
                        text: browserTextWithoutFormat(message.text, multiLine: true),
                        url: browserTextWithoutFormat(message.url), line: message.line,
                        ts: message.ts))
                if s.console.count > BrowserConsoleRow.kept {
                    s.console.removeFirst(s.console.count - BrowserConsoleRow.kept)
                }
            case .lockState(let lock):
                // The guest gave the lock of this Take control back on its own: the state
                // follows, and the heartbeat stops. Its echo of a lock taken
                // changes nothing: the state follows the daemon's own write.
                guard !lock.held, lock.reason != .host, s.locked, lock.epoch == s.lockEpoch
                else { break }
                observer = releaseLock(&s)
                var step = BrowserStep(
                    actor: .agent, method: Self.lockGivenBack, detail: lock.reason.rawValue)
                step.trust = .guestRoot
                out += Self.admit(step, now, &s)
            }
            return (out, observer)
        }
        observer?.call?(false)
        return out
    }

    /// `step` when it is within the budget of its actor and kind; else it is counted
    /// for the summary. Each actor has its own budgets, and the person's
    /// steps of `personStepsAlwaysKept`, written by the daemon, are always kept.
    private static func admit(_ step: BrowserStep, _ now: EpochMicroseconds, _ s: inout State)
        -> [BrowserStep]
    {
        if step.actor == .person, step.trust == .host,
            personStepsAlwaysKept.contains(step.method)
        {
            return [step]
        }
        guard step.method.hasPrefix("Input.") else {
            var budget = s.stepBudgets[step.actor] ?? Budget(windowStart: now)
            if now - budget.windowStart >= 1_000_000 || now < budget.windowStart {
                budget = Budget(windowStart: now)
            }
            defer { s.stepBudgets[step.actor] = budget }
            guard budget.count < otherStepsPerSecond else {
                budget.dropped += 1
                budget.methods.insert(
                    knownMethods.contains(step.method) ? step.method : otherMethod)
                return []
            }
            budget.count += 1
            return [step]
        }
        var budget = s.budgets[step.actor] ?? Budget(windowStart: now)
        if now - budget.windowStart >= 1_000_000 || now < budget.windowStart {
            budget = Budget(windowStart: now)
        }
        defer { s.budgets[step.actor] = budget }
        guard budget.count < inputStepsPerSecond else {
            budget.dropped += 1
            return []
        }
        budget.count += 1
        return [step]
    }

    /// Hands a step of the person, made by the daemon from a call it relayed, to
    /// the trace writer, within the person's input budget.
    func recordPerson(_ step: BrowserStep, at now: EpochMicroseconds) {
        guard step.actor == .person, step.trust == .host, step.violation == nil else { return }
        let out = state.withLock { s in Self.flushBudgets(now, &s) + Self.admit(step, now, &s) }
        for step in out { enqueue(step) }
    }

    /// The person's step for an input event: the CDP method it becomes, and for a key only
    /// the key's name, which `BrowserStep` keeps only for named keys. Typed text is never kept.
    static func personStep(_ input: BrowserInput) -> BrowserStep {
        let method: String
        var detail: String?
        switch input.kind {
        case .mouse, .wheel: method = "Input.dispatchMouseEvent"
        case .key:
            method = "Input.dispatchKeyEvent"
            detail = input.key
        case .text: method = "Input.insertText"
        }
        return BrowserStep(actor: .person, method: method, target: input.target, detail: detail)
    }

    /// The person's step for an action. A moved download names no file.
    static func personStep(_ action: BrowserAction) -> BrowserStep {
        let method: String
        var url: String?
        switch action.kind {
        case .new:
            method = "Target.createTarget"
            url = action.url
        case .close: method = "Target.closeTarget"
        case .activate: method = "Target.activateTarget"
        case .navigate:
            method = "Page.navigate"
            url = action.url
        case .back, .forward: method = "Page.navigateToHistoryEntry"
        case .reload: method = "Page.reload"
        case .moveDownload: method = "download moved"
        case .copySelection: method = "selection copied"
        }
        return BrowserStep(
            actor: .person, method: method, target: action.target.isEmpty ? nil : action.target,
            url: url)
    }

    /// The person's step for a dialog answer: accepted or dismissed, never the prompt text.
    static func personStep(_ answer: BrowserDialogAnswer) -> BrowserStep {
        BrowserStep(
            actor: .person, method: "Page.handleJavaScriptDialog",
            detail: answer.accept ? "accepted" : "dismissed")
    }

    /// The person's step for a file chooser answer: chosen or canceled and how many files,
    /// never a path.
    static func personStep(_ answer: BrowserFileChooserAnswer) -> BrowserStep {
        BrowserStep(
            actor: .person, method: "file chooser answered",
            detail: answer.cancel ? "canceled" : "\(answer.paths.count) chosen")
    }

    /// The person's step for an HTTP sign-in answer: signed in or canceled, never the user or
    /// the password.
    static func personStep(_ answer: BrowserAuthAnswer) -> BrowserStep {
        BrowserStep(
            actor: .person, method: "sign-in answered",
            detail: answer.cancel ? "canceled" : "signed in")
    }

    /// The person's step for the lock.
    static func personStep(lock held: Bool) -> BrowserStep {
        BrowserStep(actor: .person, method: held ? "lock taken" : "lock released")
    }

    /// One summary step for each actor whose window of input steps has passed with steps
    /// dropped, or for every actor when `now` is nil (the channel ended).
    private static func flushBudgets(_ now: EpochMicroseconds?, _ s: inout State) -> [BrowserStep] {
        var out: [BrowserStep] = []
        for actor in BrowserStep.Actor.allCases {
            guard var budget = s.budgets[actor], budget.dropped > 0 else { continue }
            if let now, now - budget.windowStart < 1_000_000, now >= budget.windowStart {
                continue
            }
            var summary = BrowserStep(
                actor: actor, method: "\(budget.dropped) input steps not recorded")
            summary.trust = actor == .agent ? .guestRoot : .host
            out.append(summary)
            budget.dropped = 0
            s.budgets[actor] = budget
        }
        for actor in BrowserStep.Actor.allCases {
            guard var budget = s.stepBudgets[actor], budget.dropped > 0,
                now.map({ $0 - budget.windowStart >= 1_000_000 || $0 < budget.windowStart })
                    ?? true
            else { continue }
            // The summary names the actor whose steps it counts.
            var summary = BrowserStep(
                actor: actor, method: "\(budget.dropped) steps not recorded",
                detail: budget.methods.sorted().joined(separator: " "))
            summary.trust = actor == .agent ? .guestRoot : .host
            out.append(summary)
            budget.dropped = 0
            budget.methods = []
            s.stepBudgets[actor] = budget
        }
        return out
    }

    /// The trace step of a `browserEvent`. An empty `target`, `url` or `detail` is no
    /// value. A method off `knownMethods` and not `Input.*` or `Target.*` becomes `other` with
    /// no detail. A step of `scriptMethods` keeps the guest's detail through `scriptDetail`; any other `Runtime.*` step keeps none, and `secret typed` keeps a host
    /// name only. `BrowserStep` drops any other detail that could hold typed
    /// text.
    static func step(_ event: BrowserEventMessage) -> BrowserStep? {
        let method = event.method
        let known =
            knownMethods.contains(method) || method.hasPrefix("Input.")
            || method.hasPrefix("Target.")
        var detail: String? = known ? event.detail : nil
        if method.hasPrefix("Runtime.") {
            detail = scriptMethods.contains(method) ? scriptDetail(event.detail) : nil
        }
        if method == secretTyped, !isHostName(event.detail) { detail = nil }
        // What the guest reports is the agent's, seen by the guest's root. The
        // guest's `actor: person` is never believed; the daemon writes the person's steps. A
        // claim is kept as the detail "claimed person".
        if event.actor == .person { detail = BrowserStep.claimedPerson }
        var step = BrowserStep(
            actor: .agent, method: known ? method : otherMethod,
            target: event.target.isEmpty ? nil : event.target, url: event.url, detail: detail)
        step.trust = .guestRoot
        return step.violation == nil ? step : nil
    }

    /// The script commands whose detail (the script's length and its first characters, from
    /// the guest) the trace keeps.
    static let scriptMethods: Set<String> = [
        "Runtime.evaluate", "Runtime.callFunctionOn", "Runtime.compileScript", "Runtime.runScript",
    ]

    /// The guest's detail of a script step as the trace keeps it: every `avs_` placeholder
    /// masked again (a second guard after the guest's), control characters made spaces, and
    /// cut to `BrowserStep.maxDetailBytes` on a character boundary. Nil when nothing is left.
    static func scriptDetail(_ text: String) -> String? {
        var out = ""
        var scalars = Array(text.unicodeScalars)[...]
        let prefix = Array("avs_".unicodeScalars)
        while let first = scalars.first {
            if scalars.starts(with: prefix) {
                scalars = scalars.dropFirst(prefix.count)
                while let c = scalars.first, c.properties.isAlphabetic || ("0"..."9").contains(c) {
                    scalars = scalars.dropFirst()
                }
                out += "avs_[masked]"
                continue
            }
            scalars = scalars.dropFirst()
            out.unicodeScalars.append(first.value < 0x20 || first.value == 0x7F ? " " : first)
        }
        while out.utf8.count > BrowserStep.maxDetailBytes { out.removeLast() }
        let kept = out.trimmingCharacters(in: .whitespaces)
        return kept.isEmpty ? nil : kept
    }

    /// 1 to 253 ASCII letters, digits, dots and hyphens.
    static func isHostName(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard (1...253).contains(bytes.count) else { return false }
        return bytes.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == 0x2E || $0 == 0x2D
        }
    }

    // MARK: The trace writer

    /// Hands `step` to the writer without waiting. Counts it when the writer is behind.
    func enqueue(_ step: BrowserStep) {
        if case .dropped = sink.yield(step) {
            state.withLock { $0.unwritten += 1 }
        }
    }

    /// Starts the one writer of this run's steps, once. After each step it reports the steps
    /// dropped while it was behind as one gap.
    func startWriter(
        record: @escaping @Sendable (BrowserStep) async -> Void,
        gap: @escaping @Sendable (String) async -> Void
    ) {
        let steps = self.steps
        state.withLock { s in
            guard s.writer == nil, !s.closed else { return }
            s.writer = Task { [self] in
                for await step in steps {
                    await record(step)
                    let lost = state.withLock { s -> Int in
                        defer { s.unwritten = 0 }
                        return s.unwritten
                    }
                    if lost > 0 {
                        await gap("\(lost) browser steps not recorded: the trace was behind.")
                    }
                }
            }
        }
    }

    // MARK: To the coordinator

    /// The state now. The open prompt shown is the oldest of each kind. The selection is
    /// delivered once and then cleared.
    func snapshot() -> Snapshot {
        state.withLock {
            let selection = $0.selection
            $0.selection = nil
            return Snapshot(
                connected: $0.connection != nil, tabs: $0.tabs, focus: $0.focus,
                dialog: $0.dialog, downloads: $0.downloads, locked: $0.locked,
                frameSeq: $0.picture?.seq ?? 0, fileChooser: $0.choosers.first?.prompt,
                auth: $0.auths.first?.prompt, selection: selection)
        }
    }

    /// The console rows that came since the last call, oldest first. Each is given once.
    func takeConsole() -> [BrowserConsoleRow] {
        state.withLock {
            let rows = $0.console
            $0.console = []
            return rows
        }
    }

    /// Receives the daemon's log lines.
    func observeLog(_ log: @escaping @Sendable (String) -> Void) {
        state.withLock { $0.log = log }
    }

    /// The person asked for the selection of `target`: the one answer that comes
    /// in time is kept. A newer request replaces an older one.
    func expectSelection(target: String, at now: EpochMicroseconds) {
        state.withLock { $0.selectionAsked = (target, now + Self.selectionWait) }
    }

    /// The latest picture when its number is above `afterSeq`. Never waits.
    func latestPicture(after afterSeq: Int) -> Picture? {
        state.withLock { s in
            guard let picture = s.picture, picture.seq > afterSeq else { return nil }
            return picture
        }
    }

    /// Called with the new value each time the lock changes, for the standby clock.
    func observeLock(_ observer: @escaping @Sendable (Bool) -> Void) {
        state.withLock { $0.lockObserver = observer }
    }

    /// Takes `held` as the lock state once the guest has it on connection `generation`. A
    /// change on a connection that has ended since is ignored: the guest released the lock
    /// when it ended.
    func setLocked(_ held: Bool, epoch: Int, generation: Int) {
        let observer = state.withLock { s -> LockObserver? in
            guard s.connection != nil, s.generation == generation else { return nil }
            if held { s.lockEpoch = epoch }
            guard s.locked != held else { return nil }
            s.locked = held
            return LockObserver(call: s.lockObserver)
        }
        observer?.call?(held)
    }

    /// The lock is no longer held: the channel ended or the run is ending.
    /// The lock's epoch and the connection it was taken on, while it is held: the heartbeat
    /// goes only there.
    var heldLock: (epoch: Int, generation: Int)? {
        state.withLock { s in
            s.locked && s.connection != nil ? (s.lockEpoch, s.generation) : nil
        }
    }

    private func releaseLock(_ s: inout State) -> LockObserver? {
        guard s.locked else { return nil }
        s.locked = false
        return LockObserver(call: s.lockObserver)
    }

    /// The observer to call after a change of the lock, outside the state's lock.
    private struct LockObserver {
        var call: (@Sendable (Bool) -> Void)?
    }

    private static func key(_ kind: PromptKind, _ id: String) -> String { "\(kind.rawValue):\(id)" }

    /// The URL of `target` in `tabs`, if it is there.
    private static func url(of target: String, _ tabs: BrowserTabs?) -> String? {
        tabs?.tabs.first { $0.id == target }?.url
    }

    /// Ends the prompts whose page closed or navigated.
    private static func expirePrompts(_ s: inout State) {
        let tabs = s.tabs
        func gone(_ target: String, _ url: String?) -> Bool {
            guard let now = Self.url(of: target, tabs) else { return true }
            return url != nil && now != url
        }
        s.choosers.removeAll { gone($0.prompt.target, $0.url) }
        s.auths.removeAll { gone($0.prompt.target, $0.url) }
    }

    /// Keeps at most `promptsKept` open prompts; the oldest go first.
    private static func capPrompts(_ s: inout State) {
        while s.choosers.count + s.auths.count > promptsKept {
            if !s.choosers.isEmpty { s.choosers.removeFirst() } else { s.auths.removeFirst() }
        }
    }

    /// Takes the person's answer to the open prompt `id` of `kind`: the first answer
    /// wins. A second answer gets "already answered"; any other id is refused without being
    /// echoed. The prompt comes back with `restore` when the answer could not be sent.
    func takeAnswer(_ kind: PromptKind, id: String) throws(AviaryError) {
        let taken = state.withLock { s -> Bool? in
            let open: Bool =
                switch kind {
                case .fileChooser: s.choosers.contains { $0.prompt.id == id }
                case .auth: s.auths.contains { $0.prompt.id == id }
                }
            guard open else {
                return s.answered.contains(Self.key(kind, id)) ? false : nil
            }
            switch kind {
            case .fileChooser: s.choosers.removeAll { $0.prompt.id == id }
            case .auth: s.auths.removeAll { $0.prompt.id == id }
            }
            s.answered.append(Self.key(kind, id))
            if s.answered.count > Self.answeredKept { s.answered.removeFirst() }
            return true
        }
        switch taken {
        case true?: return
        case false?:
            throw AviaryError(.invalidState, message: "That browser request was already answered.")
        case nil:
            let what = kind == .fileChooser ? "file chooser" : "sign-in request"
            throw AviaryError(.notFound, message: "The run's browser has no \(what) with that id.")
        }
    }

    /// Opens again a prompt whose answer did not reach the guest.
    func restore(_ chooser: BrowserFileChooser?, _ auth: BrowserAuthRequest?) {
        state.withLock { s in
            if let chooser {
                s.answered.removeAll { $0 == Self.key(.fileChooser, chooser.id) }
                s.choosers.insert(
                    Open(prompt: chooser, url: Self.url(of: chooser.target, s.tabs)), at: 0)
            }
            if let auth {
                s.answered.removeAll { $0 == Self.key(.auth, auth.id) }
                s.auths.insert(Open(prompt: auth, url: Self.url(of: auth.target, s.tabs)), at: 0)
            }
        }
    }

    /// The open prompt `id` of `kind`, for `restore`.
    func openPrompt(_ kind: PromptKind, id: String) -> (BrowserFileChooser?, BrowserAuthRequest?) {
        state.withLock { s in
            switch kind {
            case .fileChooser: (s.choosers.first { $0.prompt.id == id }?.prompt, nil)
            case .auth: (nil, s.auths.first { $0.prompt.id == id }?.prompt)
            }
        }
    }

    /// The dialog that waits now has `id`.
    func hasDialog(_ id: String) -> Bool {
        state.withLock { $0.dialog?.id == id }
    }

    /// The open connection and its number, or nil.
    var current: (connection: any GuestConnection, generation: Int)? {
        state.withLock { s in s.connection.map { ($0, s.generation) } }
    }

    /// The reader of the open connection; its value is the reason the connection ended.
    var reader: Task<String?, Never>? {
        state.withLock { $0.reader }
    }

    /// Takes a place for one write. False when `maxWritesInFlight` are under way.
    func beginWrite() -> Bool {
        state.withLock { s in
            guard s.writes < Self.maxWritesInFlight else { return false }
            s.writes += 1
            return true
        }
    }

    func endWrite() {
        state.withLock { $0.writes -= 1 }
    }

    /// Keeps `connection` and starts reading it. False, with the connection closed, after
    /// `close()` or when one is open already.
    func attach(
        _ connection: any GuestConnection,
        now: @escaping @Sendable () -> EpochMicroseconds
    ) -> Bool {
        let generation = state.withLock { s -> Int? in
            guard !s.closed, s.connection == nil else { return nil }
            s.connection = connection
            s.generation += 1
            return s.generation
        }
        guard let generation else {
            connection.close()
            return false
        }
        let reader = Task { [self] () -> String? in
            let reason = await Self.relay(connection, into: self, now: now)
            connection.close()
            let (summaries, observer) = state.withLock { s -> ([BrowserStep], LockObserver?) in
                let summaries = Self.flushBudgets(nil, &s)
                guard s.generation == generation else { return (summaries, nil) }
                s.connection = nil
                return (summaries, releaseLock(&s))
            }
            for step in summaries { enqueue(step) }
            observer?.call?(false)
            return reason
        }
        state.withLock { s in
            if s.generation == generation { s.reader = reader }
            if s.closed { reader.cancel() }
        }
        return true
    }

    /// Forgets the connection of `generation` as its reader would at its end, and closes it.
    func drop(_ generation: Int) {
        let (connection, observer) = state.withLock {
            s -> ((any GuestConnection)?, LockObserver?) in
            guard s.generation == generation, let connection = s.connection else {
                return (nil, nil)
            }
            s.connection = nil
            return (connection, releaseLock(&s))
        }
        connection?.close()
        observer?.call?(false)
    }

    /// The most bytes one read takes from the connection.
    static let readBytes = 64 * 1024

    /// The reason a channel that ended cleanly gives.
    static let closedReason = "The run's browser channel closed."

    /// Reads the guest's messages until the end of the stream. Returns the reason it ended, in
    /// the daemon's own words, never a value of the guest.
    static func relay(
        _ connection: any GuestConnection, into browser: RunBrowser,
        now: @Sendable () -> EpochMicroseconds
    ) async -> String {
        var decoder = BrowserStreamDecoder()
        while !Task.isCancelled {
            let bytes: [UInt8]
            do {
                bytes = try await connection.read(maxLength: readBytes)
            } catch {
                return closedReason
            }
            if bytes.isEmpty {
                do {
                    try decoder.finish()
                } catch {
                    return "The run's browser channel ended in the middle of a message."
                }
                return closedReason
            }
            var input = bytes[...]
            do {
                while let message = try decoder.next(from: &input) {
                    for step in browser.receive(message, at: now()) { browser.enqueue(step) }
                }
            } catch {
                return "The run's browser channel was closed: the guest broke the protocol."
            }
        }
        return closedReason
    }

    /// The run is ending: the connection closes, the lock is released, and none opens again.
    /// The writer stores the steps it holds, then ends.
    func close() {
        let (connection, reader, observer, summaries) = state.withLock {
            s -> ((any GuestConnection)?, Task<String?, Never>?, LockObserver?, [BrowserStep]) in
            s.closed = true
            // The summaries of a flood the run ended in go before the queue ends.
            let taken = (s.connection, s.reader, releaseLock(&s), Self.flushBudgets(nil, &s))
            s.connection = nil
            s.reader = nil
            return taken
        }
        for step in summaries { enqueue(step) }
        sink.finish()
        reader?.cancel()
        connection?.close()
        observer?.call?(false)
    }
}
