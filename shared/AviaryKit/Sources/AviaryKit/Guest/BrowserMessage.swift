import Foundation

// MARK: The agent browser channel

/// The frame types of the browser channel, port 1016.
///
/// Every frame has the header of the control port: a 4-byte big-endian length and a type byte.
/// A frame of type `json` carries one JSON message of at most `Frame.maxPayloadLength` bytes. A
/// `browserFrame` message is followed at once by one frame of type `body` that carries its JPEG
/// picture, at most `BrowserLimits.bodyBytes`. A body frame anywhere else, a JSON frame where a
/// body must come, an unknown frame type, an unknown message type or a message that breaks its
/// schema is refused, and the decoder refuses every later call: the stream is closed.
///
/// The Go side is `guest/linux/internal/proto/browser.go`. The sample bytes in its
/// `browser_test.go` and in `BrowserMessageTests.swift` are the same.
public enum BrowserFrameType {
    /// One JSON message.
    public static let json: UInt8 = 0x01
    /// The JPEG body of a `browserFrame`. Its type; 0x02, the next free type.
    public static let body: UInt8 = 0x02
}

/// Limits of the browser channel. Every number here. The Go side has the same
/// numbers (`browser.go`). String lengths count UTF-8 bytes.
public enum BrowserLimits {
    /// The largest JPEG body: 8 MiB.
    public static let bodyBytes = 8 << 20
    /// The most page targets of a run.
    public static let tabs = 20
    /// The longest target, dialog or download id.
    public static let targetBytes = 64
    /// The longest tab title.
    public static let titleBytes = 1024
    /// The longest URL.
    public static let urlBytes = 8192
    /// The longest dialog message, default prompt or prompt answer.
    public static let dialogBytes = 8192
    /// The longest text of one input of kind `text`.
    public static let textBytes = 64 << 10
    /// The longest key or code name of a key event.
    public static let keyBytes = 64
    /// The longest text of one key event.
    public static let keyTextBytes = 16
    /// The longest autocomplete attribute.
    public static let autocompleteBytes = 256
    /// The longest host name (RFC 1035).
    public static let hostBytes = 253
    /// The most downloads in one `browserDownloads`.
    public static let downloads = 100
    /// The longest download file name.
    public static let nameBytes = 255
    /// The longest CDP method name in `browserEvent`: `BrowserStep.maxMethodBytes`.
    public static let methodBytes = BrowserStep.maxMethodBytes
    /// The longest detail of a `browserEvent`: `BrowserStep.maxDetailBytes`, so a step
    /// that passes the wire is never dropped from the trace for its detail.
    public static let detailBytes = BrowserStep.maxDetailBytes
    /// The largest width or height of a picture, in the header and in the JPEG's own SOF marker. The number 4096.
    public static let frameSide = 4096
    /// The largest viewport width or height, in points. As
    /// `frameSide`.
    public static let viewSide = frameSide
    /// The smallest viewport width or height, in points. 32, the app's step.
    public static let viewMin = 32
    /// The largest backing scale of the Mac's screen.
    public static let scaleMax = 3
    /// The largest x or y of a mouse or wheel event.
    public static let coordinate = 65535
    /// The largest wheel delta, either way.
    public static let wheelDelta = 100_000
    /// The largest CDP modifier mask (Alt, Ctrl, Meta, Shift).
    public static let modifiers = 15
    /// The largest click count.
    public static let clickCount = 3
    /// The largest Windows virtual key code.
    public static let keyCode = 255
    /// The longest copied selection. The guest cuts a longer one.
    public static let selectionBytes = 64 << 10
    /// The longest text of a `browserConsole`. The guest cuts a longer one.
    public static let consoleBytes = 4096
    /// The longest accept attribute of a file chooser.
    public static let acceptBytes = 1024
    /// The longest realm of an HTTP sign-in request.
    public static let realmBytes = 1024
    /// The longest scheme of an HTTP sign-in request.
    public static let schemeBytes = 64
    /// The most paths of one file chooser answer.
    public static let chooserPaths = 100
    /// The longest path of a file chooser answer.
    public static let pathBytes = 4096
    /// The longest user name of an HTTP sign-in answer.
    public static let userBytes = 1024
    /// The longest password of an HTTP sign-in answer.
    public static let passwordBytes = 1024
}

// MARK: Guest to host

/// One page target.
public struct BrowserTab: Sendable, Equatable, Hashable {
    public var id: String
    public var title: String
    public var url: String
    public var loading: Bool
    /// Empty when the page has no opener.
    public var openerId: String

    public init(id: String, title: String, url: String, loading: Bool, openerId: String = "") {
        self.id = id
        self.title = title
        self.url = url
        self.loading = loading
        self.openerId = openerId
    }
}

/// `browserTabs`: the page targets, the one the agent works in and the one the host watches
/// (each empty when none).
public struct BrowserTabs: Sendable, Equatable, Hashable {
    public var tabs: [BrowserTab]
    public var agentTarget: String
    public var viewed: String

    public init(tabs: [BrowserTab], agentTarget: String, viewed: String) {
        self.tabs = tabs
        self.agentTarget = agentTarget
        self.viewed = viewed
    }
}

/// `browserFrame`: one screencast picture of `target`, with its JPEG body.
public struct BrowserPicture: Sendable, Equatable, Hashable {
    public var target: String
    public var seq: Int
    public var width: Int
    public var height: Int
    public var body: [UInt8]

    public init(target: String, seq: Int, width: Int, height: Int, body: [UInt8]) {
        self.target = target
        self.seq = seq
        self.width = width
        self.height = height
        self.body = body
    }
}

/// The kind of field that has the focus.
public enum BrowserFocusKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case none, text, secret
}

/// `browserFocus`: what kind of field has the focus in `target`.
public struct BrowserFocus: Sendable, Equatable, Hashable {
    public var target: String
    public var kind: BrowserFocusKind
    public var autocomplete: String
    public var host: String
    /// The `n` of the last host input the guest handled before it probed this focus.
    /// 0 when the report has no `echo` (an older guest): it never releases a held key.
    public var echo: Int
    /// The guest's token for the focused field in its frame: the host sends it
    /// back with each printable key. "" is no field and is left off the wire.
    public var field: String
    /// Why a secret field is secret: one of `reasons`; "" otherwise.
    public var reason: String
    /// The guest dropped printable keys sent for another field than the focused one. False is left off the wire.
    public var dropped: Bool

    /// The values of `reason`.
    public static let reasons = ["type", "autocomplete", "name", "sticky", "frame", "shadow"]

    public init(
        target: String, kind: BrowserFocusKind, autocomplete: String, host: String, echo: Int = 0,
        field: String = "", reason: String = "", dropped: Bool = false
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
}

/// The CDP dialog types.
public enum BrowserDialogType: String, Sendable, Equatable, Hashable, CaseIterable {
    case alert, confirm, prompt, beforeunload
}

/// `browserDialog`: a JavaScript dialog that `target` opened.
///
/// The field is named `type`, which is the member that names the message. On
/// the wire it is `dialogType`.
public struct BrowserDialog: Sendable, Equatable, Hashable {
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
}

/// The state of a download.
public enum BrowserDownloadState: String, Sendable, Equatable, Hashable, CaseIterable {
    case inProgress, completed, canceled
}

/// One download. `total` is 0 when not known.
public struct BrowserDownload: Sendable, Equatable, Hashable {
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
}

/// Who took a browser step.
public enum BrowserActor: String, Sendable, Equatable, Hashable, CaseIterable {
    case agent, person
}

/// `browserEvent`: one browser step for the trace. It never holds typed text or file
/// names.
public struct BrowserEventMessage: Sendable, Equatable, Hashable {
    public var actor: BrowserActor
    public var method: String
    public var target: String
    public var url: String
    public var detail: String

    public init(actor: BrowserActor, method: String, target: String, url: String, detail: String) {
        self.actor = actor
        self.method = method
        self.target = target
        self.url = url
        self.detail = detail
    }
}

/// `browserFileChooser`: a file chooser that `target` opened. `accept` is the input's
/// accept attribute, empty when it has none.
public struct BrowserFileChooser: Sendable, Equatable, Hashable {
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
}

/// `browserAuth`: an HTTP sign-in request of a site that `target` loads. Every field
/// comes from the VM and is untrusted.
public struct BrowserAuthRequest: Sendable, Equatable, Hashable {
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
}

/// `browserSelection`: the selected text of `target`, at most `selectionBytes`.
public struct BrowserSelection: Sendable, Equatable, Hashable {
    public var target: String
    public var text: String

    public init(target: String, text: String) {
        self.target = target
        self.text = text
    }
}

/// The level of a `browserConsole`; an uncaught exception is `error`.
public enum BrowserConsoleLevel: String, Sendable, Equatable, Hashable, CaseIterable {
    case log, info, warning, error, debug
}

/// `browserConsole`: one console message or uncaught exception of the watched tab. It is
/// for the console drawer only and never reaches the trace. `line` is 0 when unknown; `ts` is
/// Unix time in milliseconds.
public struct BrowserConsoleMessage: Sendable, Equatable, Hashable {
    public var target: String
    public var level: BrowserConsoleLevel
    public var text: String
    public var url: String
    public var line: Int
    public var ts: Int

    public init(
        target: String, level: BrowserConsoleLevel, text: String, url: String, line: Int,
        ts: Int
    ) {
        self.target = target
        self.level = level
        self.text = text
        self.url = url
        self.line = line
        self.ts = ts
    }
}

/// Why the guest's lock state changed: `taken` when it took the lock,
/// `host` when the host released it, `hostQuiet` when the host sent no heartbeat for 10 s,
/// `hostReplaced` when a new host connection came.
public enum BrowserLockReason: String, Sendable, Equatable, Hashable, CaseIterable {
    case taken
    case host
    case hostQuiet = "host quiet"
    case hostReplaced = "host replaced"
}

/// `browserLockState`: the guest's lock state for the person's Take control `epoch`.
public struct BrowserLockState: Sendable, Equatable, Hashable {
    public var held: Bool
    public var epoch: Int
    public var reason: BrowserLockReason

    public init(held: Bool, epoch: Int, reason: BrowserLockReason) {
        self.held = held
        self.epoch = epoch
        self.reason = reason
    }
}

/// A browser message from the guest to the host.
public enum GuestBrowserMessage: Sendable, Equatable, Hashable {
    case tabs(BrowserTabs)
    case frame(BrowserPicture)
    case focus(BrowserFocus)
    case dialog(BrowserDialog)
    case downloads([BrowserDownload])
    case event(BrowserEventMessage)
    case console(BrowserConsoleMessage)
    case fileChooser(BrowserFileChooser)
    case auth(BrowserAuthRequest)
    case selection(BrowserSelection)
    case lockState(BrowserLockState)
}

// MARK: Host to guest

/// `browserWatch`: send the screencast of `target`, or stop it when `target` is empty (how the host stops watching).
public struct BrowserWatch: Sendable, Equatable, Hashable {
    public var target: String
    public var maxWidth: Int
    public var maxHeight: Int
    /// The pane's size in points and the screen's backing scale: the guest sizes
    /// the watched page's viewport to them. Optional members, present together or not at all;
    /// 0 is none and is left off the wire.
    public var viewWidth: Int
    public var viewHeight: Int
    public var scale: Int

    public init(
        target: String, maxWidth: Int, maxHeight: Int, viewWidth: Int = 0, viewHeight: Int = 0,
        scale: Int = 0
    ) {
        self.target = target
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.viewWidth = viewWidth
        self.viewHeight = viewHeight
        self.scale = scale
    }

    /// Whether the optional view members are set.
    public var hasView: Bool { viewWidth != 0 || viewHeight != 0 || scale != 0 }
}

/// The page a run's browser opens first (Settings > Browser > Start page).
public enum BrowserStartPage {
    /// The default.
    public static let standard = "https://iraven.io"
    /// What the guest gets for an empty setting: a blank tab.
    public static let blank = "about:blank"

    /// Whether `text` may be the setting: empty (a blank tab), or a page `isPage` takes.
    public static func isValid(_ text: String) -> Bool { text.isEmpty || isPage(text) }

    /// One narrow grammar, the same as the guest's `ValidStartPage`, with shared
    /// test cases: "about:blank", or "http://" or "https://" (lowercase), then printable ASCII
    /// with no space; the host is letters, digits, dots and hyphens, or a bracketed IPv6
    /// literal; an optional port is 1 to 65535; no user part; every "%" is followed by two hex
    /// digits.
    public static func isPage(_ text: String) -> Bool {
        if text == blank { return true }
        let bytes = Array(text.utf8)
        guard bytes.count <= BrowserLimits.urlBytes else { return false }
        let rest: ArraySlice<UInt8>
        if text.hasPrefix("https://") {
            rest = bytes[8...]
        } else if text.hasPrefix("http://") {
            rest = bytes[7...]
        } else {
            return false
        }
        let chars = Array(rest)
        func hex(_ c: UInt8) -> Bool {
            (0x30...0x39).contains(c) || (0x61...0x66).contains(c) || (0x41...0x46).contains(c)
        }
        for (i, c) in chars.enumerated() {
            if c <= 0x20 || c >= 0x7f { return false }
            if c == UInt8(ascii: "%"),
                i + 2 >= chars.count || !hex(chars[i + 1]) || !hex(chars[i + 2])
            {
                return false
            }
        }
        let stop = chars.firstIndex { "/?#".utf8.contains($0) } ?? chars.count
        let authority = Array(chars[..<stop])
        func all(_ s: ArraySlice<UInt8>, _ set: String) -> Bool {
            !s.isEmpty && s.allSatisfy { set.utf8.contains($0) }
        }
        var host = authority[...]
        var port: ArraySlice<UInt8> = []
        if authority.first == UInt8(ascii: "[") {
            guard let end = authority.firstIndex(of: UInt8(ascii: "]")), end >= 2,
                all(authority[1..<end], "0123456789abcdefABCDEF:.")
            else { return false }
            host = authority[...end]
            port = authority[(end + 1)...]
            if let first = port.first, first != UInt8(ascii: ":") { return false }
        } else {
            if let colon = authority.firstIndex(of: UInt8(ascii: ":")) {
                host = authority[..<colon]
                port = authority[colon...]
            }
            guard
                all(host, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
            else { return false }
        }
        if !port.isEmpty {
            let digits = port.dropFirst()
            guard digits.count <= 5, all(digits, "0123456789") else { return false }
            let n = digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
            guard (1...65535).contains(n) else { return false }
        }
        return true
    }

    /// The setting as the guest takes it: the blank tab for an empty one.
    public static func wire(_ setting: String) -> String { setting.isEmpty ? blank : setting }
}

/// The kinds of input.
public enum BrowserInputKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case mouse, wheel, key, text
}

/// `browserInput`: one input event of the person, with the CDP fields of its kind. Only the
/// members of the kind go on the wire, and the others must keep their defaults:
///
/// - mouse: target, kind, event, x, y, button, clickCount, modifiers
/// - wheel: target, kind, x, y, deltaX, deltaY, modifiers
/// - key: target, kind, event, key, code, text, keyCode, modifiers
/// - text: target, kind, text
///
/// the exact CDP fields; these are those of `Input.dispatchMouseEvent`,
/// `Input.dispatchKeyEvent` and `Input.insertText`.
public struct BrowserInput: Sendable, Equatable, Hashable {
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
    /// Numbers the host's inputs and actions of a run, increasing. 0 is none and is left
    /// off the wire.
    public var n = 0
    /// Key and text only: the guest's token of the field the key is for, and
    /// whether the host treats that field as secret. The guest drops the key when the focus
    /// is elsewhere, or when the field is secret and `secret` is false. "" and false are left
    /// off the wire.
    public var field = ""
    public var secret = false

    public init(target: String, kind: BrowserInputKind) {
        self.target = target
        self.kind = kind
    }

    /// The members of each kind, `type` left out.
    static let keys: [BrowserInputKind: [String]] = [
        .mouse: ["target", "kind", "event", "x", "y", "button", "clickCount", "modifiers"],
        .wheel: ["target", "kind", "x", "y", "deltaX", "deltaY", "modifiers"],
        .key: ["target", "kind", "event", "key", "code", "text", "keyCode", "modifiers"],
        .text: ["target", "kind", "text"],
    ]
    static let mouseEvents = ["mousePressed", "mouseReleased", "mouseMoved"]
    static let mouseButtons = ["none", "left", "middle", "right", "back", "forward"]
    static let keyEvents = ["keyDown", "keyUp", "rawKeyDown", "char"]
}

/// The kinds of `browserAction`.
public enum BrowserActionKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case new, close, activate, navigate, back, forward, reload, moveDownload, copySelection
}

/// `browserAction`: one action of the person. `new` takes an optional url; `close`,
/// `activate`, `back`, `forward`, `reload` and `copySelection` a target; `navigate` a target and a url;
/// `moveDownload` a download id. The members a kind does not take stay empty.
public struct BrowserAction: Sendable, Equatable, Hashable {
    public var kind: BrowserActionKind
    public var target: String
    public var url: String
    public var downloadId: String
    /// Numbers the action among the host's inputs; 0 is none and is left off the wire.
    public var n = 0

    public init(
        kind: BrowserActionKind, target: String = "", url: String = "", downloadId: String = "",
        n: Int = 0
    ) {
        self.kind = kind
        self.target = target
        self.url = url
        self.downloadId = downloadId
        self.n = n
    }
}

/// `browserDialogAnswer`: the answer to the dialog `id`.
public struct BrowserDialogAnswer: Sendable, Equatable, Hashable {
    public var id: String
    public var accept: Bool
    public var promptText: String

    public init(id: String, accept: Bool, promptText: String = "") {
        self.id = id
        self.accept = accept
        self.promptText = promptText
    }
}

/// `browserFileChooserAnswer`: cancel the file chooser `id`, or give it `paths`. The
/// guest takes only paths inside the run's project folder or the download folder.
public struct BrowserFileChooserAnswer: Sendable, Equatable, Hashable {
    public var id: String
    public var cancel: Bool
    public var paths: [String]

    public init(id: String, cancel: Bool, paths: [String] = []) {
        self.id = id
        self.cancel = cancel
        self.paths = paths
    }
}

/// `browserAuthAnswer`: cancel the HTTP sign-in request `id`, or give it a user and password. The password is always a fake made by the secret path, never the real value.
public struct BrowserAuthAnswer: Sendable, Equatable, Hashable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    public var id: String
    public var cancel: Bool
    public var user: String
    public var password: String

    public init(id: String, cancel: Bool, user: String = "", password: String = "") {
        self.id = id
        self.cancel = cancel
        self.user = user
        self.password = password
    }

    /// Never the user or the password, so a log line or an interpolation holds neither.
    public var description: String { "BrowserAuthAnswer(id: \(id), cancel: \(cancel))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["id": id, "cancel": cancel]) }
}

/// What `browserProfile` asks for. The member's name; it is `action`.
/// `off`: the run's sign-ins could not be set up, so the browser stays off.
public enum BrowserProfileAction: String, Sendable, Equatable, Hashable, CaseIterable {
    case restore, save, off
}

/// A browser message from the host to the guest.
public enum HostBrowserMessage: Sendable, Equatable, Hashable {
    case watch(BrowserWatch)
    case input(BrowserInput)
    case action(BrowserAction)
    case dialogAnswer(BrowserDialogAnswer)
    case fileChooserAnswer(BrowserFileChooserAnswer)
    case authAnswer(BrowserAuthAnswer)
    /// `browserLock`: take (`held`) or give back the control lock. `epoch` (1 or more)
    /// names one Take control of the person; the heartbeat repeats it.
    case lock(held: Bool, epoch: Int)
    /// `browserProfile`; `startPage` (restore only) is the page the first tab
    /// opens, "" none (the guest's default).
    case profile(BrowserProfileAction, startPage: String = "")
}

// MARK: Checks

extension WireCheck {
    /// A target, dialog or download id: identifier characters, at most `targetBytes`.
    fileprivate func target(_ value: String, _ field: String, allowEmpty: Bool = false)
        throws(AviaryError)
    {
        try string(value, field, .identifier, BrowserLimits.targetBytes, allowEmpty: allowEmpty)
    }

    fileprivate func oneOf(_ value: String, _ field: String, _ options: [String])
        throws(AviaryError)
    {
        guard options.contains(value) else {
            throw GuestWireError.message(
                context,
                "\"\(field)\" is \(WireJSON.quoted(value)), not one of "
                    + options.joined(separator: ", "))
        }
    }
}

extension GuestBrowserMessage {
    static let context = "browser, guest to host"

    /// The value of the message's `type` member.
    public var typeName: String {
        switch self {
        case .tabs: "browserTabs"
        case .frame: "browserFrame"
        case .focus: "browserFocus"
        case .dialog: "browserDialog"
        case .downloads: "browserDownloads"
        case .event: "browserEvent"
        case .console: "browserConsole"
        case .fileChooser: "browserFileChooser"
        case .auth: "browserAuth"
        case .selection: "browserSelection"
        case .lockState: "browserLockState"
        }
    }

    /// Throws when a field breaks the schema or a limit. A picture's body is checked too.
    public func validate() throws(AviaryError) {
        try validateHeader()
        if case .frame(let picture) = self {
            try Self.checkBody(picture.body, width: picture.width, height: picture.height)
        }
    }

    func validateHeader() throws(AviaryError) {
        let check = WireCheck(context: "\(Self.context), \(typeName)")
        switch self {
        case .tabs(let list):
            try check.count(list.tabs.count, "tabs", BrowserLimits.tabs)
            var seen = Set<String>()
            for tab in list.tabs {
                try check.target(tab.id, "id")
                try check.string(
                    tab.title, "title", .singleLine, BrowserLimits.titleBytes, allowEmpty: true)
                try check.string(
                    tab.url, "url", .singleLine, BrowserLimits.urlBytes, allowEmpty: true)
                try check.target(tab.openerId, "openerId", allowEmpty: true)
                guard seen.insert(tab.id).inserted else {
                    throw GuestWireError.message(
                        check.context, "the id \(WireJSON.quoted(tab.id)) is in more than one tab")
                }
            }
            for (field, value) in [("agentTarget", list.agentTarget), ("viewed", list.viewed)]
            where !value.isEmpty && !seen.contains(value) {
                throw GuestWireError.message(check.context, "\"\(field)\" names no tab")
            }
        case .frame(let picture):
            try check.target(picture.target, "target")
            try check.integer(picture.seq, "seq", 0...GuestLimits.maxSafeInteger)
            try check.integer(picture.width, "width", 1...BrowserLimits.frameSide)
            try check.integer(picture.height, "height", 1...BrowserLimits.frameSide)
        case .focus(let focus):
            try check.target(focus.target, "target")
            try check.string(
                focus.autocomplete, "autocomplete", .singleLine, BrowserLimits.autocompleteBytes,
                allowEmpty: true)
            try check.string(
                focus.host, "host", .visibleASCII, BrowserLimits.hostBytes, allowEmpty: true)
            try check.integer(focus.echo, "echo", 0...GuestLimits.maxSafeInteger)
            try check.target(focus.field, "field", allowEmpty: true)
            if !focus.reason.isEmpty {
                guard focus.kind == .secret else {
                    throw GuestWireError.message(
                        check.context, "\"reason\" is set on a field that is not secret")
                }
                try check.oneOf(focus.reason, "reason", BrowserFocus.reasons)
            }
        case .dialog(let dialog):
            try check.target(dialog.target, "target")
            try check.target(dialog.id, "id")
            try check.string(
                dialog.message, "message", .multiLine, BrowserLimits.dialogBytes, allowEmpty: true)
            try check.string(
                dialog.defaultPrompt, "defaultPrompt", .multiLine, BrowserLimits.dialogBytes,
                allowEmpty: true)
        case .downloads(let items):
            try check.count(items.count, "items", BrowserLimits.downloads)
            var seen = Set<String>()
            for item in items {
                try check.target(item.id, "id")
                // A name is checked as it goes on the wire: without the characters
                // `cleanDownloadName` drops. A leading dot (`.envrc`, `..`) is refused.
                let name = Self.cleanDownloadName(item.name)
                try check.string(name, "name", .singleLine, BrowserLimits.nameBytes)
                try check.integer(item.bytes, "bytes", 0...GuestLimits.maxSafeInteger)
                try check.integer(item.total, "total", 0...GuestLimits.maxSafeInteger)
                // Go compares bytes; "/" and "." are one byte each, so both sides agree.
                if name.utf8.contains(0x2F) || name.utf8.first == 0x2E {
                    throw GuestWireError.message(check.context, "\"name\" is not a file name")
                }
                guard seen.insert(item.id).inserted else {
                    throw GuestWireError.message(
                        check.context,
                        "the id \(WireJSON.quoted(item.id)) is in more than one item")
                }
            }
        case .event(let event):
            try check.string(event.method, "method", .identifier, BrowserLimits.methodBytes)
            try check.target(event.target, "target", allowEmpty: true)
            try check.string(
                event.url, "url", .singleLine, BrowserLimits.urlBytes, allowEmpty: true)
            try check.string(
                event.detail, "detail", .singleLine, BrowserLimits.detailBytes, allowEmpty: true)
        case .console(let console):
            try check.target(console.target, "target")
            try check.string(
                console.text, "text", .multiLine, BrowserLimits.consoleBytes, allowEmpty: true)
            try check.string(
                console.url, "url", .singleLine, BrowserLimits.urlBytes, allowEmpty: true)
            try check.integer(console.line, "line", 0...Int(Int32.max))
            try check.integer(console.ts, "ts", 0...GuestLimits.maxSafeInteger)
        case .fileChooser(let chooser):
            try check.target(chooser.target, "target")
            try check.target(chooser.id, "id")
            try check.string(
                chooser.accept, "accept", .singleLine, BrowserLimits.acceptBytes, allowEmpty: true)
        case .auth(let auth):
            try check.target(auth.target, "target")
            try check.target(auth.id, "id")
            try check.string(auth.host, "host", .visibleASCII, BrowserLimits.hostBytes)
            try check.string(
                auth.realm, "realm", .singleLine, BrowserLimits.realmBytes, allowEmpty: true)
            try check.string(auth.scheme, "scheme", .identifier, BrowserLimits.schemeBytes)
        case .selection(let selection):
            try check.target(selection.target, "target")
            try check.string(
                selection.text, "text", .multiLine, BrowserLimits.selectionBytes, allowEmpty: true)
        case .lockState(let state):
            try check.integer(state.epoch, "epoch", 1...GuestLimits.maxSafeInteger)
        }
    }

    /// Drops the control, format (bidirectional controls among them) and line or paragraph
    /// separator characters of a download name. Go drops the same categories.
    public static func cleanDownloadName(_ name: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: continue
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    /// Refuses a body over `bodyBytes`, one that is not a JPEG with a frame header (SOF
    /// marker), and one whose SOF size differs from the header's `width` and `height` or passes
    /// `frameSide`. It does not decode the picture; the app must still decode it with
    /// a size limit.
    static func checkBody(_ body: [UInt8], width: Int, height: Int) throws(AviaryError) {
        guard body.count <= BrowserLimits.bodyBytes else {
            throw GuestWireError.refused(
                "the browser picture is \(body.count) bytes, more than the limit of "
                    + "\(BrowserLimits.bodyBytes)")
        }
        let context = "\(context), browserFrame"
        guard let size = jpegSize(body) else {
            throw GuestWireError.message(context, "the body is not a JPEG with a frame header")
        }
        let side = BrowserLimits.frameSide
        guard size.width <= side, size.height <= side else {
            throw GuestWireError.message(
                context, "the picture is \(size.width) x \(size.height), more than \(side)")
        }
        guard size.width == width, size.height == height else {
            throw GuestWireError.message(
                context,
                "the picture is \(size.width) x \(size.height), not the \(width) x \(height) "
                    + "of the header")
        }
    }

    /// Walks the markers of a JPEG up to its first frame header (SOF0 to SOF15 without DHT, JPG
    /// and DAC) and returns the size it gives. Nil for anything else: no SOI, a segment cut
    /// short, a scan or the end before a frame header. Each step moves forward at least two
    /// bytes, so the walk ends within `body.count` steps. The Go twin is `JPEGSize`.
    public static func jpegSize(_ body: [UInt8]) -> (width: Int, height: Int)? {
        guard body.count >= 2, body[0] == 0xFF, body[1] == 0xD8 else { return nil }
        var i = 2
        while i < body.count {
            guard body[i] == 0xFF else { return nil }
            while i < body.count, body[i] == 0xFF { i += 1 }
            guard i < body.count else { return nil }
            let marker = body[i]
            i += 1
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { continue }
            if [0xD9, 0xDA, 0x00, 0xD8].contains(marker) { return nil }
            guard i + 2 <= body.count else { return nil }
            let length = Int(body[i]) << 8 | Int(body[i + 1])
            guard length >= 2, i + length <= body.count else { return nil }
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                guard length >= 7 else { return nil }
                let height = Int(body[i + 3]) << 8 | Int(body[i + 4])
                let width = Int(body[i + 5]) << 8 | Int(body[i + 6])
                guard width > 0, height > 0 else { return nil }
                return (width, height)
            }
            i += length
        }
        return nil
    }

    /// Decodes one message from a JSON payload. A `browserFrame` comes with an empty body; the
    /// stream decoder adds it.
    static func decodeHeader(payload: [UInt8]) throws(AviaryError) -> GuestBrowserMessage {
        let (type, members) = try WireJSON.message(payload, context: context)
        let message: GuestBrowserMessage
        switch type {
        case "browserTabs":
            let f = try WireFields(members, type, keys: ["tabs", "agentTarget", "viewed"])
            var tabs: [BrowserTab] = []
            for element in try f.array("tabs", limit: BrowserLimits.tabs) {
                let g = try Self.object(
                    element, type, "tabs",
                    keys: ["id", "title", "url", "loading", "openerId"])
                tabs.append(
                    BrowserTab(
                        id: try g.string("id"), title: try g.string("title"),
                        url: try g.string("url"), loading: try g.bool("loading"),
                        openerId: try g.string("openerId")))
            }
            message = .tabs(
                BrowserTabs(
                    tabs: tabs, agentTarget: try f.string("agentTarget"),
                    viewed: try f.string("viewed")))
        case "browserFrame":
            let f = try WireFields(members, type, keys: ["target", "seq", "width", "height"])
            message = .frame(
                BrowserPicture(
                    target: try f.string("target"), seq: try f.integer("seq"),
                    width: try f.integer("width"), height: try f.integer("height"), body: []))
        case "browserFocus":
            // F4: `echo` is optional; an older guest leaves it out, and a present one is 1 or
            // more, so each value has one form.
            // Review C1 and C2: `field`, `reason` and `dropped` are optional the same way,
            // present only when set.
            var keys: Set<String> = ["target", "kind", "autocomplete", "host"]
            for key in ["echo", "field", "reason", "dropped"] where members[key] != nil {
                keys.insert(key)
            }
            let f = try WireFields(members, type, keys: keys)
            var echo = 0
            if keys.contains("echo") {
                echo = try f.integer("echo")
                if echo < 1 {
                    throw GuestWireError.message(type, "\"echo\" is \(echo), not 1 or more")
                }
            }
            var field = ""
            var reason = ""
            for key in ["field", "reason"] where keys.contains(key) {
                let value = try f.string(key)
                if value.isEmpty {
                    throw GuestWireError.message(type, "\"\(key)\" is empty; leave it out")
                }
                if key == "field" { field = value } else { reason = value }
            }
            var dropped = false
            if keys.contains("dropped") {
                dropped = try f.bool("dropped")
                if !dropped {
                    throw GuestWireError.message(type, "\"dropped\" is false; leave it out")
                }
            }
            message = .focus(
                BrowserFocus(
                    target: try f.string("target"),
                    kind: try f.choice("kind", BrowserFocusKind.self),
                    autocomplete: try f.string("autocomplete"), host: try f.string("host"),
                    echo: echo, field: field, reason: reason, dropped: dropped))
        case "browserDialog":
            let f = try WireFields(
                members, type, keys: ["target", "id", "dialogType", "message", "defaultPrompt"])
            message = .dialog(
                BrowserDialog(
                    target: try f.string("target"), id: try f.string("id"),
                    dialogType: try f.choice("dialogType", BrowserDialogType.self),
                    message: try f.string("message"), defaultPrompt: try f.string("defaultPrompt")))
        case "browserDownloads":
            let f = try WireFields(members, type, keys: ["items"])
            var items: [BrowserDownload] = []
            for element in try f.array("items", limit: BrowserLimits.downloads) {
                let g = try Self.object(
                    element, type, "items",
                    keys: ["id", "name", "bytes", "total", "state"])
                items.append(
                    BrowserDownload(
                        id: try g.string("id"), name: Self.cleanDownloadName(try g.string("name")),
                        bytes: try g.integer("bytes"), total: try g.integer("total"),
                        state: try g.choice("state", BrowserDownloadState.self)))
            }
            message = .downloads(items)
        case "browserEvent":
            let f = try WireFields(
                members, type, keys: ["actor", "method", "target", "url", "detail"])
            message = .event(
                BrowserEventMessage(
                    actor: try f.choice("actor", BrowserActor.self), method: try f.string("method"),
                    target: try f.string("target"), url: try f.string("url"),
                    detail: BrowserStep.sanitizedDetail(
                        method: try f.string("method"), detail: try f.string("detail"))))
        case "browserConsole":
            let f = try WireFields(
                members, type, keys: ["target", "level", "text", "url", "line", "ts"])
            message = .console(
                BrowserConsoleMessage(
                    target: try f.string("target"),
                    level: try f.choice("level", BrowserConsoleLevel.self),
                    text: try f.string("text"), url: try f.string("url"),
                    line: try f.integer("line"), ts: try f.integer("ts")))
        case "browserFileChooser":
            let f = try WireFields(members, type, keys: ["target", "id", "multiple", "accept"])
            message = .fileChooser(
                BrowserFileChooser(
                    target: try f.string("target"), id: try f.string("id"),
                    multiple: try f.bool("multiple"), accept: try f.string("accept")))
        case "browserAuth":
            let f = try WireFields(
                members, type, keys: ["target", "id", "host", "realm", "scheme"])
            message = .auth(
                BrowserAuthRequest(
                    target: try f.string("target"), id: try f.string("id"),
                    host: try f.string("host"), realm: try f.string("realm"),
                    scheme: try f.string("scheme")))
        case "browserSelection":
            let f = try WireFields(members, type, keys: ["target", "text"])
            message = .selection(
                BrowserSelection(target: try f.string("target"), text: try f.string("text")))
        case "browserLockState":
            let f = try WireFields(members, type, keys: ["held", "epoch", "reason"])
            message = .lockState(
                BrowserLockState(
                    held: try f.bool("held"), epoch: try f.integer("epoch"),
                    reason: try f.choice("reason", BrowserLockReason.self)))
        default:
            throw WireJSON.unknownType(type, context: context)
        }
        try message.validateHeader()
        return message
    }

    private static func object(
        _ element: WireValue, _ type: String, _ key: String, keys: Set<String>
    ) throws(AviaryError) -> WireFields {
        guard case .object(let members) = element else {
            throw GuestWireError.message(
                type, "\"\(key)\" is \(element.kind), not a list of objects")
        }
        return try WireFields(members, "\(type) \(key)", keys: keys)
    }
}

extension HostBrowserMessage {
    static let context = "browser, host to guest"

    /// The value of the message's `type` member.
    public var typeName: String {
        switch self {
        case .watch: "browserWatch"
        case .input: "browserInput"
        case .action: "browserAction"
        case .dialogAnswer: "browserDialogAnswer"
        case .fileChooserAnswer: "browserFileChooserAnswer"
        case .authAnswer: "browserAuthAnswer"
        case .lock: "browserLock"
        case .profile: "browserProfile"
        }
    }

    /// Throws when a field breaks the schema or a limit.
    public func validate() throws(AviaryError) {
        let check = WireCheck(context: "\(Self.context), \(typeName)")
        switch self {
        case .watch(let watch):
            try check.target(watch.target, "target", allowEmpty: true)
            try check.integer(watch.maxWidth, "maxWidth", 1...BrowserLimits.frameSide)
            try check.integer(watch.maxHeight, "maxHeight", 1...BrowserLimits.frameSide)
            if watch.hasView {
                try check.integer(
                    watch.viewWidth, "viewWidth", BrowserLimits.viewMin...BrowserLimits.viewSide)
                try check.integer(
                    watch.viewHeight, "viewHeight", BrowserLimits.viewMin...BrowserLimits.viewSide)
                try check.integer(watch.scale, "scale", 1...BrowserLimits.scaleMax)
            }
        case .input(let input):
            try Self.validate(input, check)
            try check.integer(input.n, "n", 0...GuestLimits.maxSafeInteger)
        case .action(let action):
            try check.integer(action.n, "n", 0...GuestLimits.maxSafeInteger)
            try check.target(action.target, "target", allowEmpty: true)
            try check.string(
                action.url, "url", .singleLine, BrowserLimits.urlBytes, allowEmpty: true)
            try check.target(action.downloadId, "downloadId", allowEmpty: true)
            let kind = action.kind
            let needsTarget = kind != .new && kind != .moveDownload
            let takesURL = kind == .new || kind == .navigate
            if needsTarget != !action.target.isEmpty {
                throw Self.misfit(check, "target", kind)
            }
            if (kind == .navigate && action.url.isEmpty) || (!takesURL && !action.url.isEmpty) {
                throw Self.misfit(check, "url", kind)
            }
            if (kind == .moveDownload) != !action.downloadId.isEmpty {
                throw Self.misfit(check, "downloadId", kind)
            }
        case .dialogAnswer(let answer):
            try check.target(answer.id, "id")
            try check.string(
                answer.promptText, "promptText", .multiLine, BrowserLimits.dialogBytes,
                allowEmpty: true)
        case .fileChooserAnswer(let answer):
            try Self.validate(answer, check)
        case .authAnswer(let answer):
            try check.target(answer.id, "id")
            try check.string(
                answer.user, "user", .singleLine, BrowserLimits.userBytes, allowEmpty: true)
            try check.string(
                answer.password, "password", .singleLine, BrowserLimits.passwordBytes,
                allowEmpty: true)
            if answer.cancel, !answer.user.isEmpty || !answer.password.isEmpty {
                throw GuestWireError.message(check.context, "\"user\" does not fit \"cancel\"")
            }
        case .lock(_, let epoch):
            try check.integer(epoch, "epoch", 1...GuestLimits.maxSafeInteger)
        case .profile(let action, let startPage):
            if startPage.isEmpty { break }
            if action != .restore {
                throw GuestWireError.message(
                    check.context, "\"startPage\" does not fit the action \(action.rawValue)")
            }
            if !BrowserStartPage.isPage(startPage) {
                throw GuestWireError.message(
                    check.context, "\"startPage\" is not an http or https URL or about:blank")
            }
        }
    }

    private static func misfit(_ check: WireCheck, _ field: String, _ kind: BrowserActionKind)
        -> AviaryError
    {
        GuestWireError.message(
            check.context, "\"\(field)\" does not fit the kind \(WireJSON.quoted(kind.rawValue))")
    }

    /// Refuses paths with cancel, no path without it, and a path that is not absolute, not
    /// clean or holds "..". Where a path may lie is the guest's check, which opens it without
    /// links. The Go twin is `BrowserFileChooserAnswer.Validate`.
    private static func validate(_ answer: BrowserFileChooserAnswer, _ check: WireCheck)
        throws(AviaryError)
    {
        try check.target(answer.id, "id")
        try check.count(answer.paths.count, "paths", BrowserLimits.chooserPaths)
        if answer.cancel != answer.paths.isEmpty {
            throw GuestWireError.message(check.context, "\"paths\" does not fit \"cancel\"")
        }
        for path in answer.paths {
            try check.string(path, "paths", .absolutePath, BrowserLimits.pathBytes)
            try check.string(path, "paths", .singleLine, BrowserLimits.pathBytes)
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            let clean = path == "/" || !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
            if !clean {
                throw GuestWireError.message(
                    check.context, "\"paths\" holds a path that is not clean")
            }
        }
    }

    private static func validate(_ input: BrowserInput, _ check: WireCheck) throws(AviaryError) {
        try check.target(input.target, "target")
        let used = Set(BrowserInput.keys[input.kind] ?? [])
        if used.contains("event") {
            let events = input.kind == .key ? BrowserInput.keyEvents : BrowserInput.mouseEvents
            try check.oneOf(input.event, "event", events)
        }
        if used.contains("x") {
            try check.integer(input.x, "x", 0...BrowserLimits.coordinate)
            try check.integer(input.y, "y", 0...BrowserLimits.coordinate)
            try check.integer(input.modifiers, "modifiers", 0...BrowserLimits.modifiers)
        }
        if used.contains("button") {
            try check.oneOf(input.button, "button", BrowserInput.mouseButtons)
            try check.integer(input.clickCount, "clickCount", 0...BrowserLimits.clickCount)
        }
        if used.contains("deltaX") {
            let range = -BrowserLimits.wheelDelta...BrowserLimits.wheelDelta
            try check.integer(input.deltaX, "deltaX", range)
            try check.integer(input.deltaY, "deltaY", range)
        }
        if used.contains("key") {
            try check.string(input.key, "key", .singleLine, BrowserLimits.keyBytes)
            try check.string(
                input.code, "code", .identifier, BrowserLimits.keyBytes, allowEmpty: true)
            try check.string(
                input.text, "text", .multiLine, BrowserLimits.keyTextBytes, allowEmpty: true)
            try check.integer(input.keyCode, "keyCode", 0...BrowserLimits.keyCode)
            try check.integer(input.modifiers, "modifiers", 0...BrowserLimits.modifiers)
        }
        if input.kind == .text {
            try check.string(input.text, "text", .multiLine, BrowserLimits.textBytes)
        }
        try check.target(input.field, "field", allowEmpty: true)
        var kept = BrowserInput(target: input.target, kind: input.kind)
        kept.n = input.n
        if input.kind == .key || input.kind == .text {
            (kept.field, kept.secret) = (input.field, input.secret)
        }
        if used.contains("event") { kept.event = input.event }
        if used.contains("x") {
            (kept.x, kept.y, kept.modifiers) = (input.x, input.y, input.modifiers)
        }
        if used.contains("button") {
            (kept.button, kept.clickCount) = (input.button, input.clickCount)
        }
        if used.contains("deltaX") { (kept.deltaX, kept.deltaY) = (input.deltaX, input.deltaY) }
        if used.contains("key") {
            (kept.key, kept.code, kept.keyCode, kept.modifiers) =
                (input.key, input.code, input.keyCode, input.modifiers)
        }
        if used.contains("text") { kept.text = input.text }
        guard kept == input else {
            throw GuestWireError.message(
                check.context,
                "a member of another kind than \(WireJSON.quoted(input.kind.rawValue)) is set")
        }
    }

    /// The message as canonical JSON (RFC 8785). Throws when a field breaks a limit.
    public func payload() throws(AviaryError) -> [UInt8] {
        try validate()
        var members: [String: JSONValue]
        switch self {
        case .watch(let watch):
            members = [
                "target": .string(watch.target), "maxWidth": WireJSON.integer(watch.maxWidth),
                "maxHeight": WireJSON.integer(watch.maxHeight),
            ]
            if watch.hasView {
                members["viewWidth"] = WireJSON.integer(watch.viewWidth)
                members["viewHeight"] = WireJSON.integer(watch.viewHeight)
                members["scale"] = WireJSON.integer(watch.scale)
            }
        case .input(let input):
            let all: [String: JSONValue] = [
                "target": .string(input.target), "kind": .string(input.kind.rawValue),
                "event": .string(input.event), "x": WireJSON.integer(input.x),
                "y": WireJSON.integer(input.y), "button": .string(input.button),
                "clickCount": WireJSON.integer(input.clickCount),
                "deltaX": WireJSON.integer(input.deltaX), "deltaY": WireJSON.integer(input.deltaY),
                "key": .string(input.key), "code": .string(input.code),
                "text": .string(input.text), "keyCode": WireJSON.integer(input.keyCode),
                "modifiers": WireJSON.integer(input.modifiers),
            ]
            members = [:]
            for key in BrowserInput.keys[input.kind] ?? [] { members[key] = all[key] }
            if input.n != 0 { members["n"] = WireJSON.integer(input.n) }
            if !input.field.isEmpty { members["field"] = .string(input.field) }
            if input.secret { members["secret"] = .bool(true) }
        case .action(let action):
            members = [
                "kind": .string(action.kind.rawValue), "target": .string(action.target),
                "url": .string(action.url), "downloadId": .string(action.downloadId),
            ]
            if action.n != 0 { members["n"] = WireJSON.integer(action.n) }
        case .dialogAnswer(let answer):
            members = [
                "id": .string(answer.id), "accept": .bool(answer.accept),
                "promptText": .string(answer.promptText),
            ]
        case .fileChooserAnswer(let answer):
            members = [
                "id": .string(answer.id), "cancel": .bool(answer.cancel),
                "paths": .array(answer.paths.map { .string($0) }),
            ]
        case .authAnswer(let answer):
            members = [
                "id": .string(answer.id), "cancel": .bool(answer.cancel),
                "user": .string(answer.user), "password": .string(answer.password),
            ]
        case .lock(let held, let epoch):
            members = ["held": .bool(held), "epoch": WireJSON.integer(epoch)]
        case .profile(let action, let startPage):
            members = ["action": .string(action.rawValue)]
            if !startPage.isEmpty { members["startPage"] = .string(startPage) }
        }
        members["type"] = .string(typeName)
        return try WireJSON.encode(.object(members))
    }

    /// The message as bytes on the wire: one JSON frame.
    public func encoded() throws(AviaryError) -> [UInt8] {
        try Frame(type: BrowserFrameType.json, payload: payload()).encoded()
    }
}

// MARK: Stream decoder

/// An incremental decoder of the guest to host messages of the browser channel.
///
/// It holds at most one frame and, between a `browserFrame` message and its body, that
/// message. The type and the length are checked before any payload memory is reserved. After an
/// error it refuses every later call, since the stream can no longer be trusted:
/// the channel's owner closes it.
public struct BrowserStreamDecoder: Sendable {
    private var header: [UInt8] = []
    private var payload: [UInt8] = []
    private var expectedLength = 0
    private var readingPayload = false
    private var bodyFrame = false
    private var pending: BrowserPicture?
    private var failure: AviaryError?

    public init() {
        header.reserveCapacity(Frame.headerLength)
    }

    /// True when the decoder holds part of a frame or a `browserFrame` without its body.
    public var hasPartialMessage: Bool { !header.isEmpty || readingPayload || pending != nil }

    /// Takes bytes from the front of `input` until one message is complete, and returns it. The
    /// bytes after it stay in `input`. Returns `nil` once `input` is empty and no message is
    /// complete.
    public mutating func next(from input: inout ArraySlice<UInt8>) throws(AviaryError)
        -> GuestBrowserMessage?
    {
        if let failure { throw failure }
        do {
            return try step(&input)
        } catch {
            failure = error
            throw error
        }
    }

    /// Call at the end of the stream. Throws when a message was cut short.
    public func finish() throws(AviaryError) {
        if let failure { throw failure }
        if hasPartialMessage {
            throw GuestWireError.frameCutShort(
                held: readingPayload ? Frame.headerLength + payload.count : header.count)
        }
    }

    /// Every message of a complete byte buffer.
    public static func decodeAll(_ bytes: [UInt8]) throws(AviaryError) -> [GuestBrowserMessage] {
        var decoder = BrowserStreamDecoder()
        var input = bytes[...]
        var out: [GuestBrowserMessage] = []
        while let message = try decoder.next(from: &input) { out.append(message) }
        try decoder.finish()
        return out
    }

    private mutating func step(_ input: inout ArraySlice<UInt8>) throws(AviaryError)
        -> GuestBrowserMessage?
    {
        while !input.isEmpty {
            if !readingPayload {
                let take = min(Frame.headerLength - header.count, input.count)
                header.append(contentsOf: input.prefix(take))
                input.removeFirst(take)
                guard header.count == Frame.headerLength else { return nil }
                try startPayload()
            }
            let take = min(expectedLength - payload.count, input.count)
            payload.append(contentsOf: input.prefix(take))
            input.removeFirst(take)
            guard payload.count == expectedLength else { return nil }
            let bytes = payload
            let wasBody = bodyFrame
            reset()
            if wasBody, var picture = pending {
                try GuestBrowserMessage.checkBody(
                    bytes, width: picture.width, height: picture.height)
                picture.body = bytes
                pending = nil
                return .frame(picture)
            }
            let message = try GuestBrowserMessage.decodeHeader(payload: bytes)
            if case .frame(let picture) = message {
                pending = picture
                continue
            }
            return message
        }
        return nil
    }

    private mutating func startPayload() throws(AviaryError) {
        let length =
            UInt32(header[0]) << 24 | UInt32(header[1]) << 16 | UInt32(header[2]) << 8
            | UInt32(header[3])
        let type = header[4]
        switch type {
        case BrowserFrameType.json where pending != nil:
            throw GuestWireError.refused("a browserFrame without its body")
        case BrowserFrameType.body where pending == nil:
            throw GuestWireError.refused("a browser body without a browserFrame")
        case BrowserFrameType.json, BrowserFrameType.body:
            break
        default:
            throw GuestWireError.unknownFrameType(type)
        }
        let limit = type == BrowserFrameType.body ? BrowserLimits.bodyBytes : Frame.maxPayloadLength
        guard UInt64(length) <= UInt64(limit) else {
            throw GuestWireError.refused(
                "the payload is \(length) bytes, more than the limit of \(limit)")
        }
        bodyFrame = type == BrowserFrameType.body
        expectedLength = Int(length)
        payload = []
        // The buffer grows as bytes arrive, so a header alone reserves little.
        payload.reserveCapacity(min(expectedLength, 64 << 10))
        readingPayload = true
    }

    private mutating func reset() {
        header.removeAll(keepingCapacity: true)
        payload = []
        expectedLength = 0
        readingPayload = false
        bodyFrame = false
    }
}
