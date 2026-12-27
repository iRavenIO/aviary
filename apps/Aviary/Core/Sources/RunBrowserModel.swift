import AviaryKit
import CoreGraphics
import Foundation
import ImageIO
import Observation

/// The texts of the Browser tab. Every page title, address and
/// message that comes from the run's VM is shown as plain text.
public enum RunBrowserText {
    public static let unsupported =
        "This run's VM image has no browser. New runs have it."
    public static let loading = "Reading the run's browser…"
    public static let waiting = "The browser starts with the first page. Ask the agent to open one."
    public static let stopped = "The run is not running, so its browser is closed."
    public static let agentAnswered = "The agent answered this"
    public static let madeInVM = "Made in this VM"
    public static let agentHere = "The agent is in this tab"
    public static let agentElsewhere = "The agent is in another tab"
    public static let held = "The agent is paused. Its browser actions wait."
    /// The guest or the daemon gave the lock back without the person.
    public static let controlLost = "The connection to the browser was lost, so the agent went on."
    public static let takeControl = "Pause agent"
    public static let giveBack = "Resume agent"
    /// The daemon turned the browser off for this run; as the guest says it.
    public static let off =
        "The browser is off for this run: Aviary could not set up its sign-ins on the Mac. Start a new run to use the browser."
    public static let protectedHelp =
        "Protected: password and card fields are found and masked by themselves."
    public static let pauseHelp = "Pause agent: its browser actions wait until you resume it."
    public static let resumeHelp = "Resume agent"
    /// The name the start page's tab and the stopped browser's tab show.
    public static let startPageName = "iRaven"
    public static let startPageHost = "iraven.io"
    /// What a tab shows as its name: its title, else the page's host, else the address; a
    /// page at the start page's host with no title is called "iRaven".
    public static func tabName(title: String, url: String) -> String {
        if !title.isEmpty { return title }
        let host = URL(string: url)?.host(percentEncoded: false) ?? ""
        if host == startPageHost || host == "www." + startPageHost { return startPageName }
        return host.isEmpty ? url : host
    }
    /// the toolbar toggle that forces secret typing for the focused field.
    public static let secretOverride = "Secret typing"
    public static let secretOverrideHelp =
        "Secret typing: type a secret into a field the page does not mark as a password."
    /// the site a typed password is bound to, beside the shield.
    public static func passwordFor(_ site: String) -> String { "Password for \(site)" }
    /// The field is of another site than the page.
    public static func crossSite(frame: String, page: String) -> String {
        "This field belongs to \(frame), not to \(page). What you type is not sent. If you "
            + "trust \(frame), turn on Secret typing in this field and type again."
    }
    /// A caret move or a selection in a password field cleared it.
    public static let typeAgain = "Type the password again"
    /// The daemon refused a binding, so the field was cleared.
    public static let secretRefused =
        "The password could not be kept on the Mac, so the field was cleared. Type the "
        + "password again."
    public static let secretTypingLeft =
        "The page changed while you typed a password, so it was discarded. Nothing was sent."
    public static let secretTypingVM =
        "Secret typing on a page made in the VM: the fake is not kept or swapped."
    public static func protectionOff(_ host: String) -> String {
        "Protected is off for \(host): what you type here reaches the VM as it is, passwords too."
    }
    public static let signInVM = "Signing in to a page made in the VM is not available."
    public static let signInShort = "The password must have at least 8 characters."
    /// The line under the bird when no live page shows.
    public static let startingLine = "The browser is starting…"
    public static let notRunningLine =
        "The run is not running. Start it again to use the browser."
    public static let noBrowserLine = "This run's image has no browser."
    public static let consoleTitle = "Console"
    public static let consoleEmpty = "No console messages yet."
    public static let noFrame = "No picture of this tab yet."
    public static let tooManyTabs = "The run's browser has the most tabs it allows."
    public static let badAddress = "That address cannot be opened."

    /// The fixed label of a page's dialog: never Aviary's own wording.
    public static let dialogLabel = "This page says"
    /// The longest page dialog text that is shown, in characters.
    public static let dialogShownCharacters = 500

    /// The title of a page dialog: the site's host, or a fixed word when the tab is unknown.
    public static func dialogTitle(host: String?) -> String {
        let clean = (host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "A page" : String(clean.prefix(100))
    }

    /// The page's message, cut to the shown length with an ellipsis.
    public static func dialogShown(_ message: String) -> String {
        message.count <= dialogShownCharacters
            ? message : String(message.prefix(dialogShownCharacters)) + "…"
    }

    public static func downloads(_ count: Int) -> String { "Downloads (\(count))" }
}

/// Mac key events and point mapping, and the pure rules of the tab.
public enum BrowserViewRules {
    /// The tab the person views after a new list of tabs. `picked` is the tab the person chose;
    /// nil means "follow the agent". A tab opened by a page (`openerId`) becomes the viewed tab;
    /// when the viewed tab closes, the view returns to its opener. `previous` is nil before the
    /// first list.
    public static func nextPicked(
        previous: [BrowserTabRow]?, current: [BrowserTabRow], picked: String?
    ) -> String? {
        var result = picked
        let ids = Set(current.map(\.id))
        if let was = result, !ids.contains(was) {
            let opener = previous?.first { $0.id == was }?.openerId ?? ""
            result = (!opener.isEmpty && ids.contains(opener)) ? opener : nil
        }
        if let previous {
            let known = Set(previous.map(\.id))
            if let fresh = current.last(where: {
                !known.contains($0.id) && !$0.openerId.isEmpty && ids.contains($0.openerId)
            }) {
                result = fresh.id
            }
        }
        return result
    }

    /// The tab that shows: the person's pick, else the agent's tab, else the first one.
    public static func viewTarget(tabs: [BrowserTabRow], picked: String?, agentTarget: String)
        -> String
    {
        if let picked, tabs.contains(where: { $0.id == picked }) { return picked }
        if tabs.contains(where: { $0.id == agentTarget }) { return agentTarget }
        return tabs.first?.id ?? ""
    }
}

/// Where a point of the view lands in the page. The frame is drawn at the view's size, kept in
/// proportion (the picture is centred), so a point is mapped back through the same rectangle.
public enum BrowserPoint {
    /// The rectangle the picture fills inside a view of `view`.
    public static func fitRect(view: CGSize, frame: CGSize) -> CGRect {
        guard view.width > 0, view.height > 0, frame.width > 0, frame.height > 0 else {
            return .zero
        }
        let scale = min(view.width / frame.width, view.height / frame.height)
        let size = CGSize(width: frame.width * scale, height: frame.height * scale)
        return CGRect(
            x: (view.width - size.width) / 2, y: (view.height - size.height) / 2,
            width: size.width, height: size.height)
    }

    /// The page point for a view point (top left origin), clamped to the picture; nil when the
    /// picture or the view has no size.
    public static func page(_ point: CGPoint, view: CGSize, frame: CGSize) -> (x: Int, y: Int)? {
        let rect = fitRect(view: view, frame: frame)
        guard rect.width > 0, rect.height > 0 else { return nil }
        let fx = min(max((point.x - rect.minX) / rect.width, 0), 1)
        let fy = min(max((point.y - rect.minY) / rect.height, 0), 1)
        let limit = BrowserLimits.coordinate
        return (
            min(Int((fx * frame.width).rounded(.down)), limit),
            min(Int((fy * frame.height).rounded(.down)), limit)
        )
    }
}

/// "Made in the VM": a page the agent made itself, so the person is not looking at
/// somebody else's site.
public enum BrowserMadeInVM {
    /// A host of the VM itself: `localhost`, `*.localhost`, `127.0.0.0/8`, `::1`, `0.0.0.0`.
    public static func isLocalHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        if host == "::1" || host == "0:0:0:0:0:0:0:1" || host == "0.0.0.0" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII),
                part.allSatisfy(\.isNumber)
            else { return nil }
            return Int(part)
        }
        return octets.count == 4 && octets.allSatisfy { $0 <= 255 } && octets[0] == 127
    }

    /// Whether `tab` shows a page made in the VM. `guestHosts` are the guest's own addresses.
    /// A `data:` or `blob:` page counts when its opener (or, for `blob:`, its own origin) does.
    public static func isMadeInVM(
        _ tab: BrowserTabRow, in tabs: [BrowserTabRow], guestHosts: Set<String> = []
    ) -> Bool {
        check(tab, tabs, guestHosts, depth: 0)
    }

    private static func check(
        _ tab: BrowserTabRow, _ tabs: [BrowserTabRow], _ guestHosts: Set<String>, depth: Int
    ) -> Bool {
        guard depth < 8 else { return false }
        let url = tab.url.trimmingCharacters(in: .whitespaces)
        let lower = url.lowercased()
        if lower.hasPrefix("file:") { return true }
        if lower.hasPrefix("data:") || lower.hasPrefix("blob:") {
            if lower.hasPrefix("blob:"), originIsLocal(String(url.dropFirst(5)), guestHosts) {
                return true
            }
            guard !tab.openerId.isEmpty, let opener = tabs.first(where: { $0.id == tab.openerId })
            else { return false }
            return check(opener, tabs, guestHosts, depth: depth + 1)
        }
        return originIsLocal(url, guestHosts)
    }

    private static func originIsLocal(_ url: String, _ guestHosts: Set<String>) -> Bool {
        guard let host = URLComponents(string: url)?.host, !host.isEmpty else { return false }
        if isLocalHost(host) { return true }
        var bare = host.lowercased()
        if bare.hasPrefix("["), bare.hasSuffix("]") { bare = String(bare.dropFirst().dropLast()) }
        return guestHosts.contains(bare)
    }
}

/// What the person types in the address field.
public enum BrowserAddress {
    /// The address to open: `https://` is added when no scheme is given. Nil when it is empty,
    /// too long, holds a line break or is a `javascript:` address.
    public static func normalize(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.utf8.count <= BrowserLimits.urlBytes - 8,
            !trimmed.contains(where: \.isNewline)
        else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("javascript:") { return nil }
        let hasScheme: Bool = {
            guard let colon = lower.firstIndex(of: ":") else { return false }
            let scheme = lower[..<colon]
            guard let first = scheme.first, first.isLetter else { return false }
            let rest = lower[lower.index(after: colon)...]
            // "host:8080" is a host and a port, not a scheme.
            if rest.first.map(\.isNumber) == true, !rest.hasPrefix("//") { return false }
            return scheme.allSatisfy {
                $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "."
            }
        }()
        return hasScheme ? trimmed : "https://" + trimmed
    }
}

/// The paths the person types in the file chooser sheet: one VM path per line.
public enum BrowserChooserPaths {
    public static func parse(_ text: String, multiple: Bool = true) -> [String] {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return multiple ? lines : Array(lines.prefix(1))
    }
}

/// A picture from the VM is decoded only after its size is read from the header.
public enum BrowserFrameImage {
    /// The picture, or nil when it is too big, not a JPEG, or broken.
    public static func decode(_ jpeg: Data) -> CGImage? {
        let side = BrowserLimits.frameSide
        guard !jpeg.isEmpty, jpeg.count <= BrowserLimits.bodyBytes else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, options),
            CGImageSourceGetType(source) as String? == "public.jpeg",
            CGImageSourceGetCount(source) == 1,
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
            let width = props[kCGImagePropertyPixelWidth] as? Int,
            let height = props[kCGImagePropertyPixelHeight] as? Int,
            (1...side).contains(width), (1...side).contains(height)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }
}

/// The Browser tab of a run: the tabs, the latest picture of the
/// viewed tab, and the person's input while they hold control.
@MainActor @Observable
public final class RunBrowserModel {
    /// False when the run's image has no browser; nil before the first reply.
    public private(set) var supported: Bool?
    public private(set) var connected = false
    /// The daemon turned the browser off for this run.
    public private(set) var browserOff = false
    public private(set) var hasLoaded = false
    public private(set) var tabs: [BrowserTabRow] = []
    public private(set) var agentTarget = ""
    public private(set) var focus: BrowserFocusRow?
    public private(set) var dialog: BrowserDialogRow?
    /// The file chooser that waits for the person.
    public private(set) var fileChooser: BrowserFileChooserRow?
    /// A short note that a prompt went away because the agent answered it first.
    public private(set) var promptNote: String?
    /// Set by the view: puts the copied page selection on the Mac's clipboard.
    @ObservationIgnored public var writeClipboard: (@MainActor (String) -> Void)?
    public private(set) var downloads: [BrowserDownloadRow] = []
    /// The daemon says the person holds the lock.
    public private(set) var locked = false
    public private(set) var errorText: String?
    public private(set) var actionError: String?
    /// The tab the person chose; nil follows the agent.
    public private(set) var picked: String?
    public private(set) var image: CGImage?
    /// The size of the picture in pixels, from the decoded image.
    public private(set) var frameSize = CGSize.zero
    /// The person holds control: only then does the tab send input.
    public private(set) var held = false
    /// The console messages of the watched tab, oldest first; the last `consoleKept` stay.
    public private(set) var console: [BrowserConsoleRow] = []
    public static let consoleKept = 1000
    /// Whether the console drawer is open.
    public var consoleShown = false
    /// The level the drawer shows; every level by default.
    public var consoleFilter = RunBrowserConsoleFilter.all
    /// The console rows the drawer shows under `consoleFilter`, oldest first.
    public var shownConsole: [BrowserConsoleRow] {
        consoleFilter == .all ? console : console.filter { consoleFilter.admits($0.level) }
    }
    /// Set when the control went back to the agent without the person.
    public private(set) var controlNote: String?
    /// Release is offered whenever the person or the daemon says the lock is held, so a
    /// release that failed can be tried again.
    public var showsRelease: Bool { held || locked }
    /// The hosts of this run on which the person turned Protected off. Spec is silent on
    /// the app's notion of site: the app keys the toggle by the viewed page's host, since the
    /// site is computed in the gateway only.
    public private(set) var unprotectedHosts: Set<String> = []
    /// Shown once per host per run when the person turns Protected off.
    public private(set) var protectionWarning: String?
    @ObservationIgnored private var warnedHosts: Set<String> = []
    /// The host of the viewed page, lower case; empty when it has none.
    public var viewedHost: String {
        guard let url = viewedTab?.url, let host = URLComponents(string: url)?.host else {
            return ""
        }
        return host.lowercased()
    }
    /// Protected for the viewed page's host, on by default. Off: keys pass through as text.
    public var isProtected: Bool {
        get { !unprotectedHosts.contains(viewedHost) }
        set { setProtected(newValue, host: viewedHost) }
    }
    /// The secret being typed; never observed, so no copy of it outlives `zero`.
    @ObservationIgnored private var typing: BrowserSecretTyping?
    /// How many characters the secret being typed has; nil when none is typed.
    public private(set) var secretTypingCount: Int?
    /// Whether the secret being typed is for a page made in the VM.
    public private(set) var secretTypingUnbound = false
    /// The host the secret being typed is bound to.
    public var secretTypingHost: String { typing?.host ?? "" }
    /// One line when typing was discarded because the page changed.
    public private(set) var secretTypingNote: String?
    /// The tab and the page's host when typing began; a change of either discards it.
    @ObservationIgnored private var typingPage: (target: String, host: String, vm: Bool)?
    /// The guest's token of the field typing began in.
    @ObservationIgnored private var typingField: String?
    /// The focus left the field being typed in, or the guest dropped keys, with no
    /// focus move of the person. Printable keys are dropped until the person moves the focus.
    public private(set) var secretHold = false
    /// the person's "Secret typing" toggle forces the focused field to be treated
    /// as secret until the focus leaves it (`overrideField` is the field it was set for).
    public private(set) var secretOverride = false
    @ObservationIgnored private var overrideField: String?
    /// The keys pressed in a secret field; their key-ups are dropped, wherever the
    /// focus is then.
    @ObservationIgnored private var secretKeysDown: Set<UInt16> = []
    /// The tab and host of a typing a click or Tab ended with characters typed: a new
    /// typing there clears the field and asks the person to type again.
    @ObservationIgnored private var lastTyped: (target: String, host: String)?
    /// F4, fail safe: every input and action row sent to the guest carries an increasing
    /// number `n`. After one that may move the focus (a click, Tab, Return, a Command key, a
    /// navigation), no printable key goes out until a focus report echoes that number, so a
    /// slow guest can never let a real character reach a password field it moved to.
    @ObservationIgnored private var lastN = 0
    /// The `n` of the last focus-moving row sent; a focus report must echo at least this.
    @ObservationIgnored private(set) var focusMoveN = 0
    /// Set by `focusMoved`: the rows sent until the next key or paste may move the focus.
    @ObservationIgnored private var movingFocus = false
    /// When held printable keys are dropped, if no report echoed the last focus move.
    @ObservationIgnored private var heldUntil: ContinuousClock.Instant?
    /// How long a printable key waits for the focus report (F4: 2 s). Tests shorten it.
    @ObservationIgnored public var focusWait: Duration = .seconds(2)
    /// How often a held key reads the focus again.
    @ObservationIgnored public var focusPoll: Duration = .milliseconds(20)
    /// The HTTP sign-in request that waits for the person.
    public private(set) var auth: BrowserAuthRow?
    public var downloadsShown = false

    /// How many state reads a note stays, and a copy waits for its text: about 4 s and 10 s.
    static let noteReads = 8
    static let copyReads = 20
    public static let frameInterval: TimeInterval = 0.1
    /// The state is read on every this-many frame polls: about half a second.
    public static let statePollEvery = 5
    /// How long a new pane size must stay before the page's viewport follows it.
    static let resizeWait: TimeInterval = 0.25

    public let runId: String
    @ObservationIgnored private let client: any RunBrowserClient
    @ObservationIgnored private let interval: TimeInterval
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async -> Void
    @ObservationIgnored private let guestHosts: Set<String>
    @ObservationIgnored private var runActive: Bool
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var sendTail: Task<Void, Never>?
    /// The picture's size asked from the VM (the viewport times the scale), and the view's real
    /// size for mapping points.
    @ObservationIgnored private var viewSize = CGSize.zero
    @ObservationIgnored private var pointSize = CGSize.zero
    @ObservationIgnored private var lastSeq = 0
    /// The page's viewport the VM was asked for, in points, and the screen's scale.
    @ObservationIgnored private var viewport = (width: 0, height: 0, scale: 0)
    @ObservationIgnored private var resizeTask: Task<Void, Never>?
    @ObservationIgnored private var watched:
        (target: String, width: Int, height: Int, viewWidth: Int, viewHeight: Int, scale: Int)?
    @ObservationIgnored private var previousTabs: [BrowserTabRow]?
    @ObservationIgnored private var canceledAuth: String?
    /// The sign-in request whose password is on its way to the daemon.
    @ObservationIgnored private var sendingAuth: String?
    /// The prompt (dialog or chooser) the person was shown and has not answered.
    @ObservationIgnored private var shownPrompt: String?
    @ObservationIgnored private var answeredPrompts: Set<String> = []
    @ObservationIgnored private var noteLeft = 0
    @ObservationIgnored private var selectionSeq = 0
    /// State reads left in which a copied selection still goes to the clipboard.
    @ObservationIgnored private var copyWaitLeft = 0
    /// Counts the person's lock calls, so a state read that began before one is not taken as
    /// the answer to it.
    @ObservationIgnored private var lockSeq = 0

    public init(
        client: any RunBrowserClient, runId: String, runActive: Bool,
        guestHosts: Set<String> = [], interval: TimeInterval = RunBrowserModel.frameInterval,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = EventFeed.realSleep
    ) {
        self.client = client
        self.runId = runId
        self.runActive = runActive
        self.guestHosts = guestHosts
        self.interval = interval
        self.sleep = sleep
    }

    public var isPolling: Bool { task != nil }
    public var viewTarget: String {
        BrowserViewRules.viewTarget(tabs: tabs, picked: picked, agentTarget: agentTarget)
    }
    public var viewedTab: BrowserTabRow? { tabs.first { $0.id == viewTarget } }
    public var followsAgent: Bool { picked == nil }
    public var agentInViewedTab: Bool { !viewTarget.isEmpty && viewTarget == agentTarget }
    /// The host of the tab that has the open dialog, for its title.
    public var dialogHost: String? {
        guard let target = dialog?.target ?? fileChooser?.target,
            let url = tabs.first(where: { $0.id == target })?.url,
            let host = URLComponents(string: url)?.host
        else { return nil }
        return host
    }
    public var madeInVM: Bool {
        viewedTab.map { BrowserMadeInVM.isMadeInVM($0, in: tabs, guestHosts: guestHosts) } ?? false
    }
    public var canAct: Bool { runActive && supported == true }
    /// The person can always click and type; Pause agent only holds the agent.
    public var canSendInput: Bool { canAct && !viewTarget.isEmpty }
    public var canOpenTab: Bool { canAct && tabs.count < BrowserLimits.tabs }

    // MARK: Polling

    /// The tab is shown: read now, then poll the picture and the state while the run is active.
    public func show() {
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            await self.refreshState()
            var tick = 0
            while self.runActive && !Task.isCancelled {
                await self.syncWatch()
                await self.pollFrame()
                await self.sleep(self.interval)
                if Task.isCancelled { return }
                tick += 1
                if tick % Self.statePollEvery == 0 { await self.refreshState() }
            }
            if !Task.isCancelled { self.task = nil }
        }
    }

    /// The tab is hidden: stop asking, and give the control back.
    public func hide() {
        task?.cancel()
        task = nil
        watched = nil
        discardSecretTyping()
        if held { releaseControl() }
    }

    public func setRunActive(_ active: Bool) {
        guard active != runActive else { return }
        runActive = active
        if !active {
            held = false
            discardSecretTyping()
        }
        if task != nil || active { show() }
    }

    /// The size of the view in points and the screen's backing scale. The page's viewport
    /// follows it: at once the first time, then once a new size held for
    /// `resizeWait`, so a drag of the divider does not lay the page out at every step.
    public func setViewSize(_ size: CGSize, scale: CGFloat = 1) {
        guard size.width > 0, size.height > 0 else { return }
        pointSize = size
        let want = Self.viewport(size, scale: scale)
        guard want != viewport || viewSize == .zero else {
            resizeTask?.cancel()
            return
        }
        resizeTask?.cancel()
        if viewSize == .zero {
            applyViewport(want)
            return
        }
        resizeTask = Task { [weak self, sleep, wait = Self.resizeWait] in
            await sleep(wait)
            guard !Task.isCancelled else { return }
            self?.applyViewport(want)
        }
    }

    /// The viewport for a pane: whole points within the wire's limits, the scale 1 to 3.
    nonisolated static func viewport(_ size: CGSize, scale: CGFloat)
        -> (width: Int, height: Int, scale: Int)
    {
        func side(_ v: CGFloat) -> Int {
            min(max(Int(v.rounded(.down)), BrowserLimits.viewMin), BrowserLimits.viewSide)
        }
        let s = min(max(Int(scale.rounded()), 1), BrowserLimits.scaleMax)
        return (side(size.width), side(size.height), s)
    }

    private func applyViewport(_ want: (width: Int, height: Int, scale: Int)) {
        viewport = want
        let side = BrowserLimits.frameSide
        viewSize = CGSize(
            width: min(want.width * want.scale, side), height: min(want.height * want.scale, side))
    }

    /// Adds rows the daemon handed out (each only once) and keeps the last `consoleKept`.
    func takeConsole(_ rows: [BrowserConsoleRow]?) {
        guard let rows, !rows.isEmpty else { return }
        console.append(contentsOf: rows)
        let extra = console.count - Self.consoleKept
        if extra > 0 { console.removeFirst(extra) }
    }

    /// One read of the state, as the polling does it.
    public func refreshState() async {
        let seq = lockSeq
        do {
            let reply = try await client.browserState(BrowserStateRequest(runId: runId))
            hasLoaded = true
            errorText = nil
            takeConsole(reply.console)
            supported = reply.supported
            browserOff = reply.off == true
            guard reply.supported else {
                tabs = []
                return
            }
            connected = reply.connected
            agentTarget = reply.agentTarget
            focus = reply.focus
            dialog = reply.dialog
            fileChooser = reply.fileChooser
            trackPrompt(reply.dialog?.id ?? reply.fileChooser?.id)
            takeSelection(reply.selection)
            showAuth(reply.auth)
            downloads = reply.downloads
            locked = reply.locked
            // The guest gave the lock back (its channel ended or the host went quiet), so
            // the view no longer says the agent's clicks wait.
            if held, !reply.locked, seq == lockSeq {
                held = false
                controlNote = RunBrowserText.controlLost
            }
            if reply.frameSeq < lastSeq { lastSeq = 0 }
            let next = BrowserViewRules.nextPicked(
                previous: previousTabs, current: reply.tabs, picked: picked)
            previousTabs = reply.tabs
            if reply.tabs != tabs { tabs = reply.tabs }
            if next != picked { picked = next }
            checkTypingPage()
        } catch {
            hasLoaded = true
            errorText = Self.text(of: error, otherwise: "The run's browser could not be read.")
        }
    }

    /// Tells the VM which tab to send pictures of, and at what size, when that changed.
    func syncWatch() async {
        guard canAct, viewSize.width > 0 else { return }
        let want = (
            target: viewTarget, width: Int(viewSize.width), height: Int(viewSize.height),
            viewWidth: viewport.width, viewHeight: viewport.height, scale: viewport.scale
        )
        if let now = watched, now == want { return }
        let before = watched?.target
        watched = want
        if let before, before != want.target {
            image = nil
            frameSize = .zero
        }
        do {
            _ = try await client.browserWatch(
                BrowserWatchRequest(
                    runId: runId, target: want.target, maxWidth: want.width,
                    maxHeight: want.height, viewWidth: want.viewWidth,
                    viewHeight: want.viewHeight, scale: want.scale))
        } catch {
            watched = nil
            actionError = Self.text(of: error, otherwise: "The browser could not start the view.")
        }
    }

    /// One read of the latest picture.
    func pollFrame() async {
        guard canAct else { return }
        do {
            let reply = try await client.browserFrames(
                BrowserFramesRequest(runId: runId, afterSeq: lastSeq))
            guard let frame = reply.frame, frame.seq > lastSeq else { return }
            lastSeq = frame.seq
            guard frame.target == viewTarget, let decoded = BrowserFrameImage.decode(frame.jpeg)
            else { return }
            image = decoded
            frameSize = CGSize(width: decoded.width, height: decoded.height)
        } catch {
            // A missed picture is not shown as an error: the next poll tries again.
        }
    }

    // MARK: Tabs and navigation

    /// The person chooses a tab to view.
    public func pick(_ id: String) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        picked = id
        checkTypingPage()
        image = nil
        frameSize = .zero
        guard canAct else { return }
        // The tab also comes to the front in Chromium, so what the person sees is what a click
        // reaches. Sent in order with the input.
        enqueue { [client, runId] in
            _ = try await client.browserAction(
                BrowserActionRequest(runId: runId, kind: .activate, target: id))
        }
    }

    /// The view follows the agent again.
    public func followAgent() {
        picked = nil
        checkTypingPage()
        image = nil
        frameSize = .zero
    }

    public func navigate(_ text: String) async {
        guard let url = BrowserAddress.normalize(text) else {
            actionError = RunBrowserText.badAddress
            return
        }
        await act(.navigate, target: viewTarget, url: url)
    }

    public func back() async { await act(.back, target: viewTarget) }
    public func forward() async { await act(.forward, target: viewTarget) }
    public func reload() async { await act(.reload, target: viewTarget) }

    public func newTab() async {
        guard canOpenTab else {
            if canAct { actionError = RunBrowserText.tooManyTabs }
            return
        }
        await act(.new, target: "")
    }

    public func close(_ id: String) async { await act(.close, target: id) }

    public func moveDownload(_ id: String) async {
        await act(.moveDownload, target: "", downloadId: id)
    }

    private func act(
        _ kind: BrowserActionKind, target: String, url: String = "", downloadId: String = ""
    ) async {
        guard canAct else { return }
        if kind != .new, kind != .moveDownload, target.isEmpty { return }
        // An action that may move the focus is numbered in the input queue, so it reaches
        // the guest in order with the keys, and the next printable key waits for its echo.
        let moves = kind != .moveDownload && kind != .copySelection
        enqueueMain { [runId] model in
            var n: Int?
            if moves {
                try await model.submitTyped()
                model.focusMoved()
                model.movingFocus = false
                n = model.nextN()
                model.focusMoveN = n ?? 0
            }
            _ = try await model.client.browserAction(
                BrowserActionRequest(
                    runId: runId, kind: kind, target: target, url: url, downloadId: downloadId,
                    n: n))
            model.actionError = nil
        }
        await settle()
        // The queue's work sets actionError when the action failed.
        if actionError == nil { await refreshState() }
    }

    /// The sign-in request waits for the person, once per id.
    private func showAuth(_ row: BrowserAuthRow?) {
        guard let row else {
            auth = nil
            return
        }
        if row.id == canceledAuth || row.id == sendingAuth { return }
        if auth != row { auth = row }
    }

    /// Cancels the HTTP sign-in request.
    public func cancelSignIn() {
        guard let open = auth else { return }
        canceledAuth = open.id
        auth = nil
        let client = client
        let request = BrowserAuthAnswerRequest(runId: runId, id: open.id, cancel: true)
        enqueue { _ = try await client.browserAuthAnswer(request) }
    }

    /// Answers the HTTP sign-in request: the password goes through the secret path, so
    /// the VM gets a fake (`browserAuthAnswer`) and the daemon keeps the real value and hands
    /// it to the gateway, which swaps it inside `Authorization: Basic` for the host's site. On
    /// a host made in the VM nothing is sent.
    public func signIn(user: String, password: String) {
        guard canAct, let open = auth else { return }
        if BrowserMadeInVM.isLocalHost(open.host) || guestHosts.contains(open.host.lowercased()) {
            actionError = RunBrowserText.signInVM
            return
        }
        guard password.utf8.count >= 8, let fake = BrowserSecretTyping.fake(for: password) else {
            actionError = RunBrowserText.signInShort
            return
        }
        auth = nil
        sendingAuth = open.id
        let client = client
        let secret = BrowserSecretRequest(
            runId: runId, host: open.host.lowercased(), user: user, fake: fake, secret: password)
        let answer = BrowserAuthAnswerRequest(
            runId: runId, id: open.id, cancel: false, user: user, password: fake)
        enqueue { [weak self] in
            // the request is closed for the sheet only once the secret path took
            // the password; on a refusal the next state read shows the sheet again.
            do {
                _ = try await client.browserSecret(secret)
            } catch {
                await self?.signInSent(open.id, taken: false)
                throw error
            }
            await self?.signInSent(open.id, taken: true)
            _ = try await client.browserAuthAnswer(answer)
        }
    }

    private func signInSent(_ id: String, taken: Bool) {
        if sendingAuth == id { sendingAuth = nil }
        if taken { canceledAuth = id }
    }

    /// Turns Protected on or off for `host`; the warning shows the first time it goes off.
    func setProtected(_ on: Bool, host: String) {
        if on {
            unprotectedHosts.remove(host)
            return
        }
        guard !host.isEmpty else { return }
        unprotectedHosts.insert(host)
        // turning protection off does not mean "use this password".
        discardSecretTyping()
        if warnedHosts.insert(host).inserted {
            protectionWarning = RunBrowserText.protectionOff(host)
        }
    }

    public func dismissProtectionWarning() { protectionWarning = nil }

    /// Ends secret typing without a hand-off: the real value is zeroed here. The bindings
    /// already made stay in the gateway for their site, so a later submit still works.
    public func discardSecretTyping() {
        guard var current = typing else { return }
        typing = nil
        typingPage = nil
        typingField = nil
        current.zero()
        secretTypingCount = nil
        secretTypingUnbound = false
    }

    /// For tests: whether a real value is held now.
    var holdsSecret: Bool { typing.map { !$0.isZeroed } ?? false }

    /// Whether the focused field of the viewed tab is a password or card field the person
    /// types into with fakes. The focus kind comes from the guest; Protected off for the
    /// host lets keys pass as they are.
    var focusIsSecret: Bool {
        guard isProtected, let focus, focus.target == viewTarget else { return false }
        return focus.kind == .secret || overrideApplies
    }

    /// Whether the person's "Secret typing" toggle holds for the focused field now.
    private var overrideApplies: Bool {
        secretOverride && overrideField == (focus?.field ?? "") && focus?.target == viewTarget
    }

    /// The guest's token of the focused field of the viewed tab; "" when none.
    var focusField: String {
        guard let focus, focus.target == viewTarget else { return "" }
        return focus.field ?? ""
    }

    /// Turns the person's "Secret typing" toggle on or off for the focused field.
    public func setSecretOverride(_ on: Bool) {
        secretOverride = on
        overrideField = on ? focusField : nil
    }

    /// The registrable part of the host a typed secret is bound to, for the toolbar
    /// ("Password for <site>"): the last two labels, or three when the second
    /// last is short (co.uk). No public suffix list on the Mac side.
    public var secretTypingSite: String { Self.siteGuess(typing?.host ?? "") }

    /// The registrable part of `host`, guessed as `secretTypingSite` says.
    static func siteGuess(_ host: String) -> String {
        let labels = host.split(separator: ".")
        guard labels.count > 2, !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return host }
        let keep = labels[labels.count - 2].count <= 3 && labels.count > 3 ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }

    /// Whether the focus report is known to be newer than the last focus move: it echoes
    /// that move's number and is for the viewed tab. A report without echo counts as 0.
    var focusKnown: Bool {
        if let focus, focus.target != viewTarget { return false }
        return (focus?.echo ?? 0) >= focusMoveN
    }

    /// Kept by F4: the password is bound to the page where typing began. If the
    /// viewed tab or its page's host changed since (a redirect, the page's own script, a tab
    /// switch), the typing is discarded with a note, and the field's binding is dropped. True
    /// when typing may go on.
    @discardableResult
    func checkTypingPage() -> Bool {
        guard let current = typing, let page = typingPage else { return true }
        if page.target == viewTarget, page.host == viewedHost, page.vm == madeInVM { return true }
        let dropOld = current.count >= BrowserSecretTyping.minBound && current.isBound
        discardSecretTyping()
        secretTypingNote = RunBrowserText.secretTypingLeft
        if dropOld {
            let request = BrowserSecretRequest(
                runId: runId, host: current.host, user: "", fake: "", secret: "",
                target: page.target, field: current.field, drop: true)
            let client = client
            enqueue { _ = try await client.browserSecret(request) }
        }
        return false
    }

    /// Ends secret typing in the field (focus left it, Tab, Return, a click): the real value
    /// is zeroed here; the field's binding stays in the gateway for its site.
    public func endSecretTyping() { discardSecretTyping() }

    /// The caret must stay at the end of the field while the person types a secret.
    static let caretKeys: Set<String> = [
        "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End", "PageUp", "PageDown",
        "Delete",
    ]

    /// One key in the page. Run in the input queue, so the decision sees the focus and
    /// every binding before it, and a keystroke never passes the binding of the one before.
    private func keyNow(_ press: BrowserKeyMap.Press, down: Bool) async throws {
        movingFocus = false
        // A printable key (down or up: its code names the real key) waits for the focus.
        if BrowserKeyMap.named[press.macKeyCode] == nil, !press.command {
            guard try await focusReady() else { return }
        }
        let rows = BrowserKeyMap.rows(target: viewTarget, press: press, down: down)
        let printable = BrowserKeyMap.named[press.macKeyCode] == nil
        // a key pressed in a secret field never sends its key-up.
        if !down, secretKeysDown.remove(press.macKeyCode) != nil { return }
        if secretOverride, !overrideApplies { secretOverride = false }
        if typing != nil, !checkTypingPage() { return }
        // the focus left the field typed in, or the guest dropped keys, with no
        // focus move of the person: never send the next keys real.
        if focus?.dropped == true, focusKnown, !secretHold { holdSecret() }
        if typing != nil, !focusIsSecret || focusField != (typingField ?? "") { holdSecret() }
        if secretHold, printable, !press.command { return }
        guard focusIsSecret, let first = rows.first else {
            if press.command || rows.contains(where: { $0.key == "Tab" || $0.key == "Enter" }) {
                focusMoved()
            }
            for row in rows { try await sendNow(row) }
            return
        }
        // an Option character (@, [, ] on many layouts) is typed as the character it
        // makes, before typing starts too; its key event, which names the key, never goes.
        if press.option, !press.control, printable {
            if down {
                secretKeysDown.insert(press.macKeyCode)
                try await typeSecret(press.characters)
            }
            return
        }
        let modified = press.control || press.option
        if typing == nil, !printable || modified {
            // Not typing yet: keys that make no character pass, as in any field.
            for row in rows { try await sendNow(row) }
            return
        }
        switch first.key {
        case "Backspace":
            if down, typing != nil {
                guard try await secretBackspace() else { return }
            }
            for row in rows { try await sendNow(row) }
        case "Enter", "Tab":
            if down {
                try await submitTyped()
                endSecretTyping()
            }
            focusMoved()
            for row in rows { try await sendNow(row) }
        case "Escape":
            for row in rows { try await sendNow(row) }
        case let key where Self.caretKeys.contains(key) || modified:
            // A caret move or a selection inside the field: the page and the value here would
            // differ, so the field is cleared and the person types again.
            if down { try await clearField(note: true) }
        default:
            // A printable key: never sent as a key event, since its code names the real key.
            guard down, printable, !first.text.isEmpty else { return }
            secretKeysDown.insert(press.macKeyCode)
            try await typeSecret(first.text)
        }
    }

    /// Starts typing in the focused secret field: the field is cleared first, so the page
    /// holds exactly the fake this value knows.
    private func startTypingNow() async throws {
        let vm = madeInVM
        // bound to the host of the field's own document (a cross-site card
        // frame binds to its own site); none when the guest could not read it.
        let host = vm ? "" : (focus?.host ?? "")
        let again = lastTyped.map { $0.target == viewTarget && $0.host == viewedHost } ?? false
        typing = BrowserSecretTyping(host: host)
        typingPage = (viewTarget, viewedHost, vm)
        typingField = focusField
        secretTypingUnbound = vm || host.isEmpty
        secretTypingCount = 0
        secretTypingNote = again ? RunBrowserText.typeAgain : nil
        if crossSite(host), !overrideApplies {
            secretTypingNote = RunBrowserText.crossSite(
                frame: Self.siteGuess(host), page: Self.siteGuess(viewedHost))
        }
        lastTyped = nil
        try await sendClear()
    }

    /// Typed or pasted text at the end of the field: one binding and one fake character per
    /// character, each binding confirmed before its character goes to the page.
    private func typeSecret(_ text: String) async throws {
        guard text.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else {
            actionError = "A password takes only printable ASCII characters."
            return
        }
        if typing == nil { try await startTypingNow() }
        for character in text {
            guard typing != nil, checkTypingPage() else { return }
            guard let fake = typing?.type(String(character)) else { return }
            secretTypingCount = typing?.count
            var row = BrowserInputRow(target: viewTarget, kind: .text)
            row.text = fake
            try await sendNow(row)
        }
    }

    /// Backspace: the last character goes from both; the binding follows (dropped below
    /// `minBound`). False when the binding was refused and the field cleared.
    private func secretBackspace() async throws -> Bool {
        guard var current = typing, current.count > 0 else { return true }
        current.backspace()
        typing = current
        secretTypingCount = current.count
        return true
    }

    /// The binding of the typed value goes to the gateway only when the
    /// person submits or leaves the field (Return, Tab, a click, an action), and the gateway
    /// swaps it only in a short window after that. While the person types, the page holds
    /// fakes that no request swaps.
    func submitTyped() async throws {
        guard let current = typing, current.count > 0, checkTypingPage() else { return }
        // A field of another site than the page (a frame the agent may have laid
        // over the page) is bound only after the person turned on Secret typing in it.
        if crossSite(current.host), !overrideApplies {
            secretTypingNote = RunBrowserText.crossSite(
                frame: Self.siteGuess(current.host), page: Self.siteGuess(viewedHost))
            return
        }
        _ = try await bindNow()
    }

    /// Whether `host` (the field's) is of another site than the viewed page.
    private func crossSite(_ host: String) -> Bool {
        !host.isEmpty
            && Self.siteGuess(host.lowercased()) != Self.siteGuess(viewedHost.lowercased())
    }

    /// Sends the binding of the value so far and waits for the daemon's answer. On a refusal
    /// the field is cleared, the value zeroed and the person told; false then.
    private func bindNow() async throws -> Bool {
        guard let current = typing, let pair = current.binding() else { return true }
        let request = BrowserSecretRequest(
            runId: runId, host: current.host, user: "", fake: pair.fake, secret: pair.secret,
            target: typingPage?.target ?? viewTarget, field: current.field)
        do {
            _ = try await client.browserSecret(request)
            return true
        } catch {
            discardSecretTyping()
            try? await sendClear()
            secretTypingNote = RunBrowserText.secretRefused
            throw error
        }
    }

    private func dropNow(field: String, host: String) async throws {
        _ = try await client.browserSecret(
            BrowserSecretRequest(
                runId: runId, host: host, user: "", fake: "", secret: "",
                target: typingPage?.target ?? viewTarget, field: field, drop: true))
    }

    /// Clears the field in the page and here; with `note`, asks the person to type again.
    private func clearField(note: Bool) async throws {
        if let current = typing, current.isBound, current.count >= BrowserSecretTyping.minBound {
            try await dropNow(field: current.field, host: current.host)
        }
        discardSecretTyping()
        try await sendClear()
        if note { secretTypingNote = RunBrowserText.typeAgain }
    }

    /// Control-A then Backspace: selects the field's text and deletes it.
    private func sendClear() async throws {
        let all = BrowserKeyMap.Press(macKeyCode: 0, characters: "a", control: true)
        let back = BrowserKeyMap.Press(macKeyCode: 51, characters: "\u{7f}")
        for (press, down) in [(all, true), (all, false), (back, true), (back, false)] {
            for row in BrowserKeyMap.rows(target: viewTarget, press: press, down: down) {
                try await sendNow(row)
            }
        }
    }

    /// The focus may move (a click, Tab, Return, a Command key): typing ends, and the rows
    /// sent next set the number a focus report must echo before a printable key goes.
    private func focusMoved() {
        if let current = typing, current.count > 0 { lastTyped = (viewTarget, viewedHost) }
        endSecretTyping()
        secretHold = false
        movingFocus = true
        heldUntil = nil
    }

    /// Typing is discarded and printable keys are dropped until the person moves
    /// the focus, with "Type the password again".
    private func holdSecret() {
        discardSecretTyping()
        secretHold = true
        secretTypingNote = RunBrowserText.typeAgain
    }

    /// Whether a printable key may go now. It waits until a focus report echoes the last
    /// focus move, reading the state every `focusPoll`; after `focusWait` the key is dropped
    /// with "Type the password again", as is every later one until a report comes.
    func focusReady() async throws -> Bool {
        if focusKnown {
            heldUntil = nil
            return true
        }
        let until = heldUntil ?? .now + focusWait
        heldUntil = until
        while true {
            if let reply = try? await client.browserState(BrowserStateRequest(runId: runId)),
                reply.supported
            {
                focus = reply.focus
                takeConsole(reply.console)
                if reply.tabs != tabs { tabs = reply.tabs }
            }
            if focusKnown {
                heldUntil = nil
                return true
            }
            if ContinuousClock.now >= until { break }
            try await Task.sleep(for: focusPoll)
        }
        secretTypingNote = RunBrowserText.typeAgain
        return false
    }

    /// The next number of a row or action for the guest.
    private func nextN() -> Int {
        lastN += 1
        return lastN
    }

    private func sendNow(_ row: BrowserInputRow) async throws {
        var row = row
        row.n = nextN()
        if row.kind == .key || row.kind == .text {
            // the guest drops the key unless this field still has the focus.
            let field = focusField
            row.field = field.isEmpty ? nil : field
            row.secret = focusIsSecret ? true : nil
        }
        if movingFocus { focusMoveN = row.n }
        _ = try await client.browserInput(BrowserInputRequest(runId: runId, input: row))
    }

    public func answerDialog(accept: Bool, promptText: String = "") async {
        guard canAct, let open = dialog else { return }
        answeredPrompts.insert(open.id)
        do {
            _ = try await client.browserDialogAnswer(
                BrowserDialogAnswerRequest(
                    runId: runId, id: open.id, accept: accept, promptText: promptText))
            actionError = nil
            dialog = nil
        } catch {
            failedAnswer(error, id: open.id, otherwise: "The dialog could not be answered.")
        }
    }

    /// The person answers the file chooser: `paths` are paths in the run's VM; none cancels.
    public func answerFileChooser(paths: [String]) async {
        guard canAct, let open = fileChooser else { return }
        answeredPrompts.insert(open.id)
        do {
            _ = try await client.browserFileChooserAnswer(
                BrowserFileChooserAnswerRequest(
                    runId: runId, id: open.id, cancel: paths.isEmpty, paths: paths))
            actionError = nil
            fileChooser = nil
        } catch {
            failedAnswer(error, id: open.id, otherwise: "The files could not be given.")
        }
    }

    /// First answer wins: when the agent was first, the sheet gives way to a short note.
    private func failedAnswer(_ error: Error, id: String, otherwise: String) {
        let text = Self.text(of: error, otherwise: otherwise)
        if text.localizedCaseInsensitiveContains("already answered") {
            answeredPrompts.remove(id)
            dialog = nil
            fileChooser = nil
            shownPrompt = nil
            promptNote = RunBrowserText.agentAnswered
            noteLeft = Self.noteReads
        } else {
            answeredPrompts.remove(id)
            actionError = text
        }
    }

    /// A prompt that was shown and is gone without the person's answer was answered by the agent.
    private func trackPrompt(_ id: String?) {
        if let shown = shownPrompt, shown != id, !answeredPrompts.contains(shown) {
            promptNote = RunBrowserText.agentAnswered
            noteLeft = Self.noteReads
        } else if promptNote != nil {
            noteLeft -= 1
            if noteLeft <= 0 { promptNote = nil }
        }
        if let id {
            shownPrompt = id
            promptNote = nil
        } else {
            shownPrompt = nil
        }
    }

    /// Command-C: ask the page for its selection; the text comes back with a later state read.
    public func copySelection() async {
        guard canAct, !viewTarget.isEmpty else { return }
        copyWaitLeft = Self.copyReads
        await act(.copySelection, target: viewTarget)
    }

    private func takeSelection(_ row: BrowserSelectionRow?) {
        if copyWaitLeft > 0 { copyWaitLeft -= 1 }
        guard let row, row.seq > selectionSeq else { return }
        selectionSeq = row.seq
        guard copyWaitLeft > 0, !row.text.isEmpty else { return }
        copyWaitLeft = 0
        writeClipboard?(row.text)
    }

    // MARK: Control

    public func takeControl() async {
        guard canAct, !held else { return }
        lockSeq += 1
        controlNote = nil
        do {
            _ = try await client.browserLock(BrowserLockRequest(runId: runId, held: true))
            lockSeq += 1  // a read that began during the call may predate the lock
            held = true
            locked = true
            actionError = nil
        } catch {
            actionError = Self.text(of: error, otherwise: "The browser could not be taken.")
        }
    }

    /// Gives the control back at once in the view; the call follows in order after any input.
    public func releaseControl() {
        discardSecretTyping()
        guard held || locked else { return }
        held = false
        lockSeq += 1
        let before = sendTail
        sendTail = Task { [weak self, client, runId] in
            await before?.value
            do {
                _ = try await client.browserLock(BrowserLockRequest(runId: runId, held: false))
                self?.locked = false
            } catch {
                // The lock is still held: the view says so, and Release can be tried again.
                self?.held = true
                self?.actionError = Self.text(
                    of: error, otherwise: "The browser could not be given back.")
            }
        }
    }

    // MARK: Input

    public func mouse(_ event: String, at point: CGPoint, button: String, clickCount: Int) {
        guard canSendInput else { return }
        guard let page = BrowserPoint.page(point, view: pointSize, frame: frameSize) else {
            // A click ends secret typing, in order with the keys before it.
            if event == "mousePressed" {
                enqueueMain { model in
                    try await model.submitTyped()
                    model.focusMoved()
                }
            }
            return
        }
        var row = BrowserInputRow(target: viewTarget, kind: .mouse)
        row.event = event
        row.x = page.x
        row.y = page.y
        row.button = button
        row.clickCount = min(max(clickCount, 0), BrowserLimits.clickCount)
        enqueueMain { model in
            // A press or release may move the focus (the page's click handler); a pointer
            // move does not, and the guest does not probe after it.
            if event == "mouseMoved" {
                model.movingFocus = false
            } else {
                if event == "mousePressed" { try await model.submitTyped() }
                model.focusMoved()
            }
            try await model.sendNow(row)
        }
    }

    public func wheel(at point: CGPoint, deltaX: Double, deltaY: Double) {
        guard canSendInput, let page = BrowserPoint.page(point, view: pointSize, frame: frameSize)
        else { return }
        var row = BrowserInputRow(target: viewTarget, kind: .wheel)
        row.x = page.x
        row.y = page.y
        let limit = BrowserLimits.wheelDelta
        row.deltaX = min(max(Int(deltaX.rounded()), -limit), limit)
        row.deltaY = min(max(Int(deltaY.rounded()), -limit), limit)
        enqueueMain { model in
            model.movingFocus = false
            try await model.sendNow(row)
        }
    }

    /// A key of the person. It is decided in the input queue: in a password or card
    /// field it becomes a fake character, sent only after its binding is confirmed.
    public func key(_ press: BrowserKeyMap.Press, down: Bool) {
        guard canSendInput else { return }
        enqueueMain { model in
            guard model.canSendInput else { return }
            try await model.keyNow(press, down: down)
        }
    }

    /// Command-V: the clipboard goes to the page as text, in pieces the wire allows. In a
    /// password or card field it is typed at the end, character by character.
    public func paste(_ text: String) {
        guard canSendInput else { return }
        enqueueMain { model in
            guard model.canSendInput else { return }
            model.movingFocus = false
            guard try await model.focusReady() else { return }
            if model.typing != nil, !model.checkTypingPage() { return }
            if model.focus?.dropped == true || model.secretHold { return }
            if model.focusIsSecret {
                try await model.typeSecret(text)
                return
            }
            model.endSecretTyping()
            for piece in Self.pieces(of: text, bytes: BrowserLimits.textBytes) {
                var row = BrowserInputRow(target: model.viewTarget, kind: .text)
                row.text = piece
                try await model.sendNow(row)
            }
        }
    }

    /// `text` cut into pieces of at most `bytes` UTF-8 bytes, never inside a character.
    public static func pieces(of text: String, bytes: Int) -> [String] {
        var result: [String] = []
        var current = ""
        var size = 0
        for character in text {
            let n = String(character).utf8.count
            if size + n > bytes, !current.isEmpty {
                result.append(current)
                current = ""
                size = 0
            }
            current.append(character)
            size += n
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// Input and lock changes go out one after the other, so a key never passes a key.
    private func enqueue(_ work: @escaping @Sendable () async throws -> Void) {
        let before = sendTail
        sendTail = Task { [weak self] in
            await before?.value
            do { try await work() } catch {
                self?.actionError = Self.text(
                    of: error, otherwise: "The browser did not take that.")
            }
        }
    }

    /// As `enqueue`, for work that reads and changes the model in order with the input.
    private func enqueueMain(_ work: @escaping @MainActor (RunBrowserModel) async throws -> Void) {
        let before = sendTail
        sendTail = Task { [weak self] in
            await before?.value
            guard let self else { return }
            do { try await work(self) } catch {
                self.actionError = Self.text(of: error, otherwise: "The browser did not take that.")
            }
        }
    }

    /// Waits until the input sent so far has gone out.
    public func settle() async { await sendTail?.value }

    static func text(of error: Error, otherwise: String) -> String {
        let described = (error as? AviaryError)?.message ?? ""
        return described.isEmpty ? otherwise : described
    }
}

/// The level filter of the console drawer. A level the drawer does not know shows
/// as log, as its row does.
public enum RunBrowserConsoleFilter: String, CaseIterable, Sendable {
    case all, log, info, warn, error, debug

    /// The word in the drawer's menu.
    public var title: String {
        switch self {
        case .all: "All"
        case .log: "Log"
        case .info: "Info"
        case .warn: "Warn"
        case .error: "Error"
        case .debug: "Debug"
        }
    }

    /// Whether a row of `level` shows under this filter.
    public func admits(_ level: String) -> Bool {
        switch self {
        case .all: true
        case .warn: level == "warning" || level == "warn"
        case .error: level == "error"
        case .info: level == "info"
        case .debug: level == "debug"
        case .log: !["warning", "warn", "error", "info", "debug"].contains(level)
        }
    }
}
