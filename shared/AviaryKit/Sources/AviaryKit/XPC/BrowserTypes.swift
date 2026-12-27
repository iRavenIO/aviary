import Foundation

// The agent browser of a run. Protocol 46. Every text in a reply
// comes from the run's VM: show it as plain text. A picture is a JPEG from the VM: decode it
// only with a size limit.

extension BrowserInputKind: Codable {}
extension BrowserActionKind: Codable {}
extension BrowserFocusKind: Codable {}
extension BrowserDialogType: Codable {}
extension BrowserDownloadState: Codable {}

/// The limits of the browser calls.
public enum BrowserCallLimits {
    /// The largest request. Text input is at most `BrowserLimits.textBytes`,
    /// and JSON may write each byte of it as six.
    public static let requestBytes = 512 * 1024
}

/// `browserState`, `browserFrames` with `afterSeq`, and the other browser calls name a run.
public struct BrowserStateRequest: Codable, Sendable, Equatable {
    public var runId: String

    public init(runId: String) {
        self.runId = runId
    }
}

/// One tab of the run's browser.
public struct BrowserTabRow: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var url: String
    public var loading: Bool
    /// The tab that opened this one, empty when none.
    public var openerId: String

    public init(id: String, title: String, url: String, loading: Bool, openerId: String) {
        self.id = id
        self.title = title
        self.url = url
        self.loading = loading
        self.openerId = openerId
    }

    public init(_ tab: BrowserTab) {
        self.init(
            id: tab.id, title: tab.title, url: tab.url, loading: tab.loading,
            openerId: tab.openerId)
    }
}

/// The field that has the focus in a tab.
public struct BrowserFocusRow: Codable, Sendable, Equatable {
    public var target: String
    public var kind: BrowserFocusKind
    public var autocomplete: String
    public var host: String
    /// The `n` of the last input the guest handled before this report; nil or 0 from a
    /// guest that sends no echo, which never releases a held key.
    public var echo: Int?
    /// The guest's token of the focused field; nil is none.
    public var field: String?
    /// Why the field is secret; nil when it is not.
    public var reason: String?
    /// The guest dropped keys sent for another field; nil is false.
    public var dropped: Bool?

    public init(
        target: String, kind: BrowserFocusKind, autocomplete: String, host: String,
        echo: Int? = nil, field: String? = nil, reason: String? = nil, dropped: Bool? = nil
    ) {
        self.target = target
        self.kind = kind
        self.autocomplete = autocomplete
        self.host = host
        self.echo = echo
        self.field = field
        self.reason = reason
        self.dropped = dropped
    }

    public init(_ focus: BrowserFocus) {
        self.init(
            target: focus.target, kind: focus.kind, autocomplete: focus.autocomplete,
            host: focus.host, echo: focus.echo == 0 ? nil : focus.echo,
            field: focus.field.isEmpty ? nil : focus.field,
            reason: focus.reason.isEmpty ? nil : focus.reason,
            dropped: focus.dropped ? true : nil)
    }
}

/// A JavaScript dialog that waits for an answer.
public struct BrowserDialogRow: Codable, Sendable, Equatable {
    public var target: String
    public var id: String
    public var dialogType: BrowserDialogType
    public var message: String
    public var defaultPrompt: String

    public init(
        target: String, id: String, dialogType: BrowserDialogType, message: String,
        defaultPrompt: String
    ) {
        self.target = target
        self.id = id
        self.dialogType = dialogType
        self.message = message
        self.defaultPrompt = defaultPrompt
    }

    public init(_ dialog: BrowserDialog) {
        self.init(
            target: dialog.target, id: dialog.id, dialogType: dialog.dialogType,
            message: dialog.message, defaultPrompt: dialog.defaultPrompt)
    }
}

/// One download of the run's browser.
public struct BrowserDownloadRow: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var bytes: Int
    public var total: Int
    public var state: BrowserDownloadState

    public init(id: String, name: String, bytes: Int, total: Int, state: BrowserDownloadState) {
        self.id = id
        self.name = name
        self.bytes = bytes
        self.total = total
        self.state = state
    }

    public init(_ download: BrowserDownload) {
        self.init(
            id: download.id, name: download.name, bytes: download.bytes, total: download.total,
            state: download.state)
    }
}

/// `text` without Unicode format characters (bidirectional controls, zero-width characters),
/// and, unless `multiLine`, without control characters and line or paragraph separators, so a
/// text from the VM cannot look like another.
public func browserTextWithoutFormat(_ text: String, multiLine: Bool = false) -> String {
    var out = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        switch scalar.properties.generalCategory {
        case .format: continue
        case .control, .lineSeparator, .paragraphSeparator:
            if !multiLine || !["\n", "\t", "\r"].contains(scalar) { continue }
        default: break
        }
        out.append(scalar)
    }
    return String(out)
}

/// A file chooser that waits for an answer. Every field comes from the VM.
public struct BrowserFileChooserRow: Codable, Sendable, Equatable {
    public var target: String
    public var id: String
    public var multiple: Bool
    public var accept: String

    public init(target: String, id: String, multiple: Bool, accept: String) {
        self.target = target
        self.id = id
        self.multiple = multiple
        self.accept = accept
    }

    public init(_ chooser: BrowserFileChooser) {
        self.init(
            target: chooser.target, id: chooser.id, multiple: chooser.multiple,
            accept: browserTextWithoutFormat(chooser.accept))
    }
}

/// An HTTP sign-in request that waits for an answer. Every field comes from the VM.
public struct BrowserAuthRow: Codable, Sendable, Equatable {
    public var target: String
    public var id: String
    public var host: String
    public var realm: String
    public var scheme: String

    public init(target: String, id: String, host: String, realm: String, scheme: String) {
        self.target = target
        self.id = id
        self.host = host
        self.realm = realm
        self.scheme = scheme
    }

    public init(_ auth: BrowserAuthRequest) {
        self.init(
            target: auth.target, id: auth.id, host: browserTextWithoutFormat(auth.host),
            realm: browserTextWithoutFormat(auth.realm), scheme: auth.scheme)
    }
}

/// The latest copied selection of a page, numbered by the daemon so the app can tell a
/// new one from the one it has. The text comes from the page and is untrusted.
public struct BrowserSelectionRow: Codable, Sendable, Equatable {
    public var seq: Int
    public var target: String
    public var text: String

    public init(seq: Int, target: String, text: String) {
        self.seq = seq
        self.target = target
        self.text = text
    }
}

/// One console message or uncaught exception of the watched tab, numbered by the daemon.
/// The text comes from the page and is untrusted. The daemon hands each row out once and keeps
/// at most `BrowserConsoleRow.kept` between two polls; it never stores them in the trace.
public struct BrowserConsoleRow: Codable, Sendable, Equatable {
    /// How many rows the daemon keeps for the app's next poll.
    public static let kept = 1000

    public var seq: Int
    public var target: String
    /// log, info, warning, error or debug.
    public var level: String
    public var text: String
    public var url: String
    public var line: Int
    /// Unix time in milliseconds.
    public var ts: Int

    public init(
        seq: Int, target: String, level: String, text: String, url: String, line: Int, ts: Int
    ) {
        self.seq = seq
        self.target = target
        self.level = level
        self.text = text
        self.url = url
        self.line = line
        self.ts = ts
    }
}

/// `browserState(BrowserStateRequest) -> BrowserStateReply`.
public struct BrowserStateReply: Codable, Sendable, Equatable {
    public var runId: String
    /// False when the run's guest is older than the browser (protocol 13).
    public var supported: Bool
    /// True while the daemon has a connection to the run's browser channel.
    public var connected: Bool
    public var tabs: [BrowserTabRow]
    /// The tab the agent works in, empty when none.
    public var agentTarget: String
    /// The tab the picture shows, empty when none.
    public var viewed: String
    public var focus: BrowserFocusRow?
    public var dialog: BrowserDialogRow?
    public var downloads: [BrowserDownloadRow]
    /// True while the person holds the browser.
    public var locked: Bool
    /// The daemon's number of the latest picture, 0 when there is none.
    public var frameSeq: Int
    /// The file chooser that waits now.
    public var fileChooser: BrowserFileChooserRow?
    /// The HTTP sign-in request that waits now.
    public var auth: BrowserAuthRow?
    /// The latest copied selection.
    public var selection: BrowserSelectionRow?
    /// The console messages that came since the last poll, oldest first. Nil from an
    /// older daemon.
    public var console: [BrowserConsoleRow]?
    /// True when the daemon turned the browser off for this run because the sign-ins could not
    /// be set up. Nil from an older daemon.
    public var off: Bool?

    public init(
        runId: String, supported: Bool, connected: Bool = false, tabs: [BrowserTabRow] = [],
        agentTarget: String = "", viewed: String = "", focus: BrowserFocusRow? = nil,
        dialog: BrowserDialogRow? = nil, downloads: [BrowserDownloadRow] = [],
        locked: Bool = false, frameSeq: Int = 0, fileChooser: BrowserFileChooserRow? = nil,
        auth: BrowserAuthRow? = nil, selection: BrowserSelectionRow? = nil,
        console: [BrowserConsoleRow]? = nil,
        off: Bool? = nil
    ) {
        self.runId = runId
        self.supported = supported
        self.connected = connected
        self.tabs = tabs
        self.agentTarget = agentTarget
        self.viewed = viewed
        self.focus = focus
        self.dialog = dialog
        self.downloads = downloads
        self.locked = locked
        self.frameSeq = frameSeq
        self.fileChooser = fileChooser
        self.auth = auth
        self.selection = selection
        self.console = console
        self.off = off
    }
}

/// `browserWatch(BrowserWatchRequest) -> BrowserDoneReply`: show `target` in pictures of at
/// most `maxWidth` by `maxHeight`. An empty target stops the pictures.
public struct BrowserWatchRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var target: String
    public var maxWidth: Int
    public var maxHeight: Int
    /// The pane's size in points and the screen's backing scale; nil from an older
    /// app. The guest sizes the page's viewport to them.
    public var viewWidth: Int?
    public var viewHeight: Int?
    public var scale: Int?

    public init(
        runId: String, target: String, maxWidth: Int, maxHeight: Int, viewWidth: Int? = nil,
        viewHeight: Int? = nil, scale: Int? = nil
    ) {
        self.runId = runId
        self.target = target
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.viewWidth = viewWidth
        self.viewHeight = viewHeight
        self.scale = scale
    }
}

/// `browserFrames(BrowserFramesRequest) -> BrowserFramesReply`: the latest picture when its
/// number is above `afterSeq`. The call never waits for a picture.
public struct BrowserFramesRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var afterSeq: Int

    public init(runId: String, afterSeq: Int) {
        self.runId = runId
        self.afterSeq = afterSeq
    }
}

/// One picture: a JPEG whose header size the daemon checked, never decoded.
public struct BrowserFrameRow: Codable, Sendable, Equatable {
    /// The daemon's own number: it only grows within a run.
    public var seq: Int
    public var target: String
    public var width: Int
    public var height: Int
    public var jpeg: Data

    public init(seq: Int, target: String, width: Int, height: Int, jpeg: Data) {
        self.seq = seq
        self.target = target
        self.width = width
        self.height = height
        self.jpeg = jpeg
    }
}

public struct BrowserFramesReply: Codable, Sendable, Equatable {
    public var runId: String
    /// Nil when no picture is newer than `afterSeq`.
    public var frame: BrowserFrameRow?

    public init(runId: String, frame: BrowserFrameRow?) {
        self.runId = runId
        self.frame = frame
    }
}

/// One input event of the person. The fields that do not belong to `kind` stay at their zero
/// value; the daemon refuses the event otherwise.
public struct BrowserInputRow: Codable, Sendable, Equatable {
    public var target: String
    public var kind: BrowserInputKind
    public var event = ""
    public var x = 0
    public var y = 0
    public var button = ""
    public var clickCount = 0
    public var deltaX = 0
    public var deltaY = 0
    public var key = ""
    public var code = ""
    public var text = ""
    public var keyCode = 0
    public var modifiers = 0
    /// The input's number among the run's inputs and actions; 0 is none.
    public var n = 0
    /// Key and text rows: the guest's token of the field the key is for, and
    /// whether the app treats it as secret. nil is none and false.
    public var field: String?
    public var secret: Bool?

    public init(target: String, kind: BrowserInputKind) {
        self.target = target
        self.kind = kind
    }

    /// The wire form for the guest.
    public var input: BrowserInput {
        var input = BrowserInput(target: target, kind: kind)
        input.event = event
        input.x = x
        input.y = y
        input.button = button
        input.clickCount = clickCount
        input.deltaX = deltaX
        input.deltaY = deltaY
        input.key = key
        input.code = code
        input.text = text
        input.keyCode = keyCode
        input.modifiers = modifiers
        input.n = n
        if kind == .key || kind == .text {
            input.field = field ?? ""
            input.secret = secret ?? false
        }
        return input
    }
}

/// `browserInput(BrowserInputRequest) -> BrowserDoneReply`.
public struct BrowserInputRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var input: BrowserInputRow

    public init(runId: String, input: BrowserInputRow) {
        self.runId = runId
        self.input = input
    }
}

/// `browserAction(BrowserActionRequest) -> BrowserDoneReply`.
public struct BrowserActionRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var kind: BrowserActionKind
    public var target: String
    public var url: String
    public var downloadId: String
    /// The action's number among the run's inputs and actions; nil or 0 is none.
    public var n: Int?

    public init(
        runId: String, kind: BrowserActionKind, target: String = "", url: String = "",
        downloadId: String = "", n: Int? = nil
    ) {
        self.runId = runId
        self.kind = kind
        self.target = target
        self.url = url
        self.downloadId = downloadId
        self.n = n
    }

    /// The wire form for the guest.
    public var action: BrowserAction {
        BrowserAction(kind: kind, target: target, url: url, downloadId: downloadId, n: n ?? 0)
    }
}

/// `browserDialogAnswer(BrowserDialogAnswerRequest) -> BrowserDoneReply`.
public struct BrowserDialogAnswerRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var id: String
    public var accept: Bool
    public var promptText: String

    public init(runId: String, id: String, accept: Bool, promptText: String = "") {
        self.runId = runId
        self.id = id
        self.accept = accept
        self.promptText = promptText
    }
}

/// `browserFileChooserAnswer(BrowserFileChooserAnswerRequest) -> BrowserDoneReply`:
/// cancel the file chooser `id`, or give it `paths` in the run's VM.
public struct BrowserFileChooserAnswerRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var id: String
    public var cancel: Bool
    public var paths: [String]

    public init(runId: String, id: String, cancel: Bool, paths: [String] = []) {
        self.runId = runId
        self.id = id
        self.cancel = cancel
        self.paths = paths
    }
}

/// `browserAuthAnswer(BrowserAuthAnswerRequest) -> BrowserDoneReply`: cancel the HTTP
/// sign-in request `id`, or give it a user and password. The password is always a fake made
/// by the secret path, never the real value. Printing the request never shows the user
/// or the password.
public struct BrowserAuthAnswerRequest: Codable, Sendable, Equatable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    public var runId: String
    public var id: String
    public var cancel: Bool
    public var user: String
    public var password: String

    public init(runId: String, id: String, cancel: Bool, user: String = "", password: String = "") {
        self.runId = runId
        self.id = id
        self.cancel = cancel
        self.user = user
        self.password = password
    }

    public var description: String {
        "BrowserAuthAnswerRequest(runId: \(runId), id: \(id), cancel: \(cancel))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["runId": runId, "id": id, "cancel": cancel])
    }
}

/// `browserLock(BrowserLockRequest) -> BrowserDoneReply`: the person takes (`held`) or gives
/// back the browser.
public struct BrowserLockRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var held: Bool

    public init(runId: String, held: Bool) {
        self.runId = runId
        self.held = held
    }
}

/// The answer of a browser call that only sends to the run's VM.
public struct BrowserDoneReply: Codable, Sendable, Equatable {
    public var runId: String

    public init(runId: String) {
        self.runId = runId
    }
}

/// `browserSecret(BrowserSecretRequest) -> BrowserDoneReply`: the person typed a real
/// password in the Aviary app for `host`; the VM's page got `fake`. The daemon keeps `secret` in
/// the Keychain and hands it to the run's gateway, which swaps the fake for it on requests to
/// the bound site. Printing the request never shows the user, the fake or the secret. The
/// secret never goes to the VM, a log or the trace.
public struct BrowserSecretRequest: Codable, Sendable, Equatable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    public var runId: String
    public var host: String
    public var user: String
    public var fake: String
    public var secret: String
    /// The tab the person typed in: the daemon refuses the password unless
    /// that tab's page is still on `host`. Empty for the HTTP sign-in sheet, whose `host` must
    /// be the host of the sign-in request that waits.
    public var target: String
    /// The page field a password is typed into one keystroke at a time.
    /// Each request for a field replaces the field's earlier fake in the gateway. Nil for a
    /// whole password (the HTTP sign-in sheet).
    public var field: String?
    /// Removes the fake of `field` (it became too short to bind); `fake`
    /// and `secret` are empty.
    public var drop: Bool?

    public init(
        runId: String, host: String, user: String, fake: String, secret: String,
        target: String = "", field: String? = nil, drop: Bool? = nil
    ) {
        self.runId = runId
        self.host = host
        self.user = user
        self.fake = fake
        self.secret = secret
        self.target = target
        self.field = field
        self.drop = drop
    }

    public var description: String { "BrowserSecretRequest(runId: \(runId), host: \(host))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["runId": runId, "host": host]) }
}

// MARK: Kept sign-ins

/// How long the person lets shared sign-ins stay: nil is "until removed"; 7 and 30 are the
/// other choices. A run's own sign-ins go with the run and have no time.
public struct BrowserKeepTimes: Codable, Sendable, Equatable {
    public var projectDays: Int?
    public var allDays: Int?

    /// The choices Settings offers.
    public static let choices: [Int?] = [nil, 7, 30]

    public init(projectDays: Int? = nil, allDays: Int? = nil) {
        self.projectDays = projectDays
        self.allDays = allDays
    }
}

/// One site with kept sign-ins in one scope. It holds no cookie and no password.
public struct BrowserSignInEntry: Codable, Sendable, Equatable, Hashable {
    /// `run-<id>`, `project-<16 hex>` or `all`.
    public var scope: String
    public var site: String
    public var cookies: Int
    public var passwords: Int
    /// When the scope's data last changed or was used, in seconds since 1970; nil when unknown.
    public var lastUsed: Double?
    /// The project's folder, for a project scope when the daemon knows it; nil otherwise.
    public var folder: String?

    public init(
        scope: String, site: String, cookies: Int, passwords: Int, lastUsed: Double? = nil,
        folder: String? = nil
    ) {
        self.folder = folder
        self.scope = scope
        self.site = site
        self.cookies = cookies
        self.passwords = passwords
        self.lastUsed = lastUsed
    }

    /// Which kind of scope this is: `run`, `project` or `all`.
    public var kind: String {
        scope == "all" ? "all" : (scope.hasPrefix("project-") ? "project" : "run")
    }
}

/// `browserSignIns(BrowserSignInsRequest) -> BrowserSignInsReply`: the kept sign-ins, and the
/// times they stay. A `keep` in the request is saved first (and applied at once).
public struct BrowserSignInsRequest: Codable, Sendable, Equatable {
    public var keep: BrowserKeepTimes?
    /// A new start page to save first; "" is a blank tab, nil no change.
    public var startPage: String?

    public init(keep: BrowserKeepTimes? = nil, startPage: String? = nil) {
        self.keep = keep
        self.startPage = startPage
    }
}

public struct BrowserSignInsReply: Codable, Sendable, Equatable {
    public var entries: [BrowserSignInEntry]
    public var keep: BrowserKeepTimes
    /// The start page new runs open; "" is a blank tab. Nil from an older daemon.
    public var startPage: String?

    public init(entries: [BrowserSignInEntry], keep: BrowserKeepTimes, startPage: String? = nil) {
        self.entries = entries
        self.keep = keep
        self.startPage = startPage
    }
}

/// `browserSignInsRemove(BrowserSignInsRemoveRequest) -> BrowserSignInsRemoveReply`: clears a
/// whole scope (cookies, profile, passwords), or one `site` of it.
public struct BrowserSignInsRemoveRequest: Codable, Sendable, Equatable {
    public var scope: String
    public var site: String?

    public init(scope: String, site: String? = nil) {
        self.scope = scope
        self.site = site
    }
}

public struct BrowserSignInsRemoveReply: Codable, Sendable, Equatable {
    /// How many cookies went.
    public var removed: Int

    public init(removed: Int) {
        self.removed = removed
    }
}
