import AviaryKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import AviaryAppCore

/// A fake daemon for the Browser tab: a state to return and a record of every call.
final class FakeBrowserClient: RunBrowserClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _state = BrowserStateReply(runId: "r1", supported: true)
    private var _frame: BrowserFrameRow?
    private var _inputs: [BrowserInputRow] = []
    private var _actions: [BrowserActionRequest] = []
    private var _watches: [BrowserWatchRequest] = []
    private var _locks: [Bool] = []
    private var _frameRequests: [Int] = []

    var state: BrowserStateReply {
        get { lock.withLock { _state } }
        set { lock.withLock { _state = newValue } }
    }
    var frame: BrowserFrameRow? {
        get { lock.withLock { _frame } }
        set { lock.withLock { _frame = newValue } }
    }
    var inputs: [BrowserInputRow] { lock.withLock { _inputs } }
    var actions: [BrowserActionRequest] { lock.withLock { _actions } }
    var watches: [BrowserWatchRequest] { lock.withLock { _watches } }
    var locks: [Bool] { lock.withLock { _locks } }
    var frameRequests: [Int] { lock.withLock { _frameRequests } }

    func browserState(_ request: BrowserStateRequest) async throws -> BrowserStateReply { state }
    func browserFrames(_ request: BrowserFramesRequest) async throws -> BrowserFramesReply {
        lock.withLock { _frameRequests.append(request.afterSeq) }
        return BrowserFramesReply(runId: request.runId, frame: frame)
    }
    func browserWatch(_ request: BrowserWatchRequest) async throws -> BrowserDoneReply {
        lock.withLock { _watches.append(request) }
        return BrowserDoneReply(runId: request.runId)
    }
    /// Every input and secret call in the order they came.
    private var _calls: [String] = []
    var calls: [String] { lock.withLock { _calls } }
    /// A prompt guest echoes each input's number in its focus report at once. Tests of a
    /// slow or old guest turn it off.
    private var _autoEcho = true
    var autoEcho: Bool {
        get { lock.withLock { _autoEcho } }
        set { lock.withLock { _autoEcho = newValue } }
    }
    private func echoLocked(_ n: Int) {
        if _autoEcho, n > 0, _state.focus != nil { _state.focus?.echo = n }
    }
    func browserInput(_ request: BrowserInputRequest) async throws -> BrowserDoneReply {
        lock.withLock {
            _inputs.append(request.input)
            _calls.append("input")
            echoLocked(request.input.n)
        }
        return BrowserDoneReply(runId: request.runId)
    }
    func browserAction(_ request: BrowserActionRequest) async throws -> BrowserDoneReply {
        lock.withLock {
            _actions.append(request)
            echoLocked(request.n ?? 0)
        }
        return BrowserDoneReply(runId: request.runId)
    }
    private var _answerFailure: String?
    private var _chooserAnswers: [BrowserFileChooserAnswerRequest] = []
    var answerFailure: String? {
        get { lock.withLock { _answerFailure } }
        set { lock.withLock { _answerFailure = newValue } }
    }
    var chooserAnswers: [BrowserFileChooserAnswerRequest] { lock.withLock { _chooserAnswers } }
    func browserDialogAnswer(_ request: BrowserDialogAnswerRequest) async throws
        -> BrowserDoneReply
    {
        if let text = answerFailure { throw AviaryError(.invalidState, message: text) }
        return BrowserDoneReply(runId: request.runId)
    }
    private var _authAnswers: [BrowserAuthAnswerRequest] = []
    var authAnswers: [BrowserAuthAnswerRequest] { lock.withLock { _authAnswers } }
    func browserFileChooserAnswer(_ request: BrowserFileChooserAnswerRequest) async throws
        -> BrowserDoneReply
    {
        if let text = answerFailure { throw AviaryError(.invalidState, message: text) }
        lock.withLock { _chooserAnswers.append(request) }
        return BrowserDoneReply(runId: request.runId)
    }
    func browserAuthAnswer(_ request: BrowserAuthAnswerRequest) async throws -> BrowserDoneReply {
        lock.withLock { _authAnswers.append(request) }
        return BrowserDoneReply(runId: request.runId)
    }
    private var _failRelease = false
    var failRelease: Bool {
        get { lock.withLock { _failRelease } }
        set { lock.withLock { _failRelease = newValue } }
    }
    private var _secrets: [BrowserSecretRequest] = []
    var secrets: [BrowserSecretRequest] { lock.withLock { _secrets } }
    private var _secretFailure: String?
    var secretFailure: String? {
        get { lock.withLock { _secretFailure } }
        set { lock.withLock { _secretFailure = newValue } }
    }
    func browserSecret(_ request: BrowserSecretRequest) async throws -> BrowserDoneReply {
        if let text = secretFailure { throw AviaryError(.invalidState, message: text) }
        lock.withLock {
            _secrets.append(request)
            _calls.append("secret")
        }
        return BrowserDoneReply(runId: request.runId)
    }
    func browserLock(_ request: BrowserLockRequest) async throws -> BrowserDoneReply {
        lock.withLock { _locks.append(request.held) }
        if !request.held, failRelease {
            throw AviaryError(.capacity, message: "The run's browser is busy. Try again.")
        }
        return BrowserDoneReply(runId: request.runId)
    }
}

private func tab(_ id: String, _ url: String = "https://example.com/", opener: String = "")
    -> BrowserTabRow
{
    BrowserTabRow(id: id, title: id, url: url, loading: false, openerId: opener)
}

/// A JPEG of the given size, made with ImageIO.
private func jpeg(width: Int, height: Int) -> Data {
    let space = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(
        data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, context.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

@MainActor private func makeModel(
    _ client: FakeBrowserClient, active: Bool = true, guestHosts: Set<String> = []
)
    -> RunBrowserModel
{
    RunBrowserModel(
        client: client, runId: "r1", runActive: active, guestHosts: guestHosts, interval: 0,
        sleep: { _ in })
}

@Suite struct BrowserTabNameTests {
    @Test func titleWinsThenHostThenAddress() {
        #expect(RunBrowserText.tabName(title: "Docs", url: "https://a.example/x") == "Docs")
        #expect(RunBrowserText.tabName(title: "", url: "https://a.example/x") == "a.example")
        #expect(RunBrowserText.tabName(title: "", url: "https://iraven.io/") == "iRaven")
        #expect(RunBrowserText.tabName(title: "", url: "about:blank") == "about:blank")
    }

    @Test func iconButtonHelpTexts() {
        #expect(
            RunBrowserText.protectedHelp
                == "Protected: password and card fields are found and masked by themselves.")
        #expect(
            RunBrowserText.pauseHelp
                == "Pause agent: its browser actions wait until you resume it.")
        #expect(RunBrowserText.resumeHelp == "Resume agent")
    }
}

@Suite struct BrowserKeyMapTests {
    private func rows(
        _ code: UInt16, _ chars: String, down: Bool = true, shift: Bool = false,
        control: Bool = false, option: Bool = false, command: Bool = false
    ) -> [BrowserInputRow] {
        BrowserKeyMap.rows(
            target: "t",
            press: .init(
                macKeyCode: code, characters: chars, shift: shift, option: option,
                control: control, command: command),
            down: down)
    }

    @Test func aLetterMakesTextAndItsCode() throws {
        let row = try #require(rows(0, "a").first)
        #expect(row.event == "keyDown")
        #expect(row.key == "a" && row.code == "KeyA" && row.text == "a")
        #expect(row.keyCode == 65 && row.modifiers == 0)
    }

    @Test func shiftMakesCapitalAndTheModifierBit() throws {
        let row = try #require(rows(0, "A", shift: true).first)
        #expect(row.text == "A" && row.key == "A" && row.modifiers == BrowserKeyMap.shift)
    }

    @Test func releaseHasNoText() throws {
        let row = try #require(rows(0, "a", down: false).first)
        #expect(row.event == "keyUp" && row.text.isEmpty && row.code == "KeyA")
    }

    @Test func enterAndArrowsAndFunctionKeys() throws {
        let enter = try #require(rows(36, "\r").first)
        #expect(enter.key == "Enter" && enter.text == "\r" && enter.keyCode == 13)
        let left = try #require(rows(123, "").first)
        #expect(left.event == "rawKeyDown" && left.key == "ArrowLeft" && left.keyCode == 37)
        let f5 = try #require(rows(96, "").first)
        #expect(f5.key == "F5" && f5.keyCode == 116)
        let back = try #require(rows(51, "").first)
        #expect(back.key == "Backspace" && back.keyCode == 8 && back.text.isEmpty)
    }

    @Test func controlAndOptionMakeNoText() throws {
        let ctrl = try #require(rows(0, "\u{01}", control: true).first)
        #expect(ctrl.event == "rawKeyDown" && ctrl.text.isEmpty)
        #expect(ctrl.modifiers == BrowserKeyMap.control)
        let alt = try #require(rows(0, "å", option: true).first)
        #expect(alt.text.isEmpty && alt.modifiers == BrowserKeyMap.alt)
    }

    @Test func commandCombinationsAreNotSentAndUnknownKeysNeither() {
        #expect(rows(8, "c", command: true).isEmpty)
        #expect(rows(9, "v", command: true).isEmpty)
        #expect(rows(200, "").isEmpty)
    }

    @Test func digitsAndPunctuationUseTheUnshiftedCodes() throws {
        let one = try #require(rows(18, "!", shift: true).first)
        #expect(one.code == "Digit1" && one.keyCode == 49 && one.text == "!")
        let slash = try #require(rows(44, "/").first)
        #expect(slash.code == "Slash" && slash.keyCode == 191)
    }

    @Test func everyRowFitsTheWireLimits() {
        let all = Array(BrowserKeyMap.printable.keys) + Array(BrowserKeyMap.named.keys)
        for code in all {
            for row in rows(code, "x") {
                #expect(row.key.utf8.count <= BrowserLimits.keyBytes)
                #expect(row.code.utf8.count <= BrowserLimits.keyBytes)
                #expect(row.text.utf8.count <= BrowserLimits.keyTextBytes)
                #expect(row.keyCode <= BrowserLimits.keyCode)
                #expect(row.modifiers <= BrowserLimits.modifiers)
            }
        }
    }
}

@Suite struct BrowserPointTests {
    @Test func aFrameThatFillsTheViewScalesBothWays() throws {
        let page = try #require(
            BrowserPoint.page(
                CGPoint(x: 320, y: 200), view: CGSize(width: 640, height: 400),
                frame: CGSize(width: 1280, height: 800)))
        #expect(page.x == 640 && page.y == 400)
    }

    @Test func aWiderViewLeavesBarsAndPointsInThemClamp() throws {
        let view = CGSize(width: 800, height: 400)
        let frame = CGSize(width: 400, height: 400)
        let rect = BrowserPoint.fitRect(view: view, frame: frame)
        #expect(rect == CGRect(x: 200, y: 0, width: 400, height: 400))
        let inside = try #require(
            BrowserPoint.page(CGPoint(x: 400, y: 200), view: view, frame: frame))
        #expect(inside.x == 200 && inside.y == 200)
        let bar = try #require(BrowserPoint.page(CGPoint(x: 10, y: 500), view: view, frame: frame))
        #expect(bar.x == 0 && bar.y == 400)
    }

    @Test func noSizeGivesNothing() {
        #expect(BrowserPoint.page(.zero, view: .zero, frame: CGSize(width: 10, height: 10)) == nil)
        #expect(BrowserPoint.page(.zero, view: CGSize(width: 10, height: 10), frame: .zero) == nil)
    }
}

@Suite struct BrowserFollowRulesTests {
    @Test func theViewFollowsTheAgentUntilThePersonPicks() {
        let tabs = [tab("a"), tab("b")]
        #expect(BrowserViewRules.viewTarget(tabs: tabs, picked: nil, agentTarget: "b") == "b")
        #expect(BrowserViewRules.viewTarget(tabs: tabs, picked: "a", agentTarget: "b") == "a")
        #expect(BrowserViewRules.viewTarget(tabs: tabs, picked: nil, agentTarget: "gone") == "a")
        #expect(BrowserViewRules.viewTarget(tabs: [], picked: nil, agentTarget: "x") == "")
    }

    @Test func aTabOpenedByAPageBecomesTheViewedTab() {
        let before = [tab("a")]
        let after = [tab("a"), tab("p", opener: "a")]
        #expect(BrowserViewRules.nextPicked(previous: before, current: after, picked: nil) == "p")
        // A tab with no opener, or the very first list, changes nothing.
        let plain = [tab("a"), tab("n")]
        #expect(BrowserViewRules.nextPicked(previous: before, current: plain, picked: nil) == nil)
        #expect(BrowserViewRules.nextPicked(previous: nil, current: after, picked: nil) == nil)
    }

    @Test func closingTheViewedTabReturnsToItsOpener() {
        let before = [tab("a"), tab("p", opener: "a")]
        let after = [tab("a")]
        #expect(BrowserViewRules.nextPicked(previous: before, current: after, picked: "p") == "a")
    }

    @Test func closingATabWithNoLiveOpenerFollowsTheAgentAgain() {
        let before = [tab("a"), tab("b")]
        #expect(
            BrowserViewRules.nextPicked(previous: before, current: [tab("a")], picked: "b") == nil)
        let chain = [tab("a"), tab("p", opener: "a"), tab("q", opener: "p")]
        #expect(
            BrowserViewRules.nextPicked(
                previous: chain, current: [tab("q", opener: "p")], picked: "p") == nil)
    }

    @Test func aPickedTabThatStaysIsKept() {
        let tabs = [tab("a"), tab("b")]
        #expect(BrowserViewRules.nextPicked(previous: tabs, current: tabs, picked: "b") == "b")
    }
}

@Suite struct BrowserMadeInVMTests {
    @Test(arguments: [
        "localhost", "LOCALHOST", "app.localhost", "127.0.0.1", "127.8.9.10", "::1", "[::1]",
        "0.0.0.0", "localhost.",
    ])
    func localHosts(_ host: String) {
        #expect(BrowserMadeInVM.isLocalHost(host))
    }

    @Test(arguments: [
        "example.com", "128.0.0.1", "10.0.0.1", "127.0.0", "127.0.0.1.example.com",
        "notlocalhost", "localhost.example.com", "::2", "",
    ])
    func otherHosts(_ host: String) {
        #expect(!BrowserMadeInVM.isLocalHost(host))
    }

    @Test func urlsOfTheVMAreMadeThere() {
        for url in [
            "http://localhost:3000/", "https://127.0.0.1/x", "http://[::1]:8080/",
            "http://0.0.0.0/", "http://my.localhost/", "file:///home/agent/index.html",
        ] {
            #expect(BrowserMadeInVM.isMadeInVM(tab("a", url), in: []), "\(url)")
        }
        #expect(!BrowserMadeInVM.isMadeInVM(tab("a", "https://example.com/"), in: []))
        #expect(!BrowserMadeInVM.isMadeInVM(tab("a", "about:blank"), in: []))
    }

    @Test func theGuestsOwnAddressCounts() {
        let page = tab("a", "http://192.168.64.5:8000/")
        #expect(!BrowserMadeInVM.isMadeInVM(page, in: []))
        #expect(BrowserMadeInVM.isMadeInVM(page, in: [], guestHosts: ["192.168.64.5"]))
    }

    @Test func dataAndBlobCountOnlyWhenOpenedFromSuchAPage() {
        let local = tab("l", "http://localhost:3000/")
        let remote = tab("r", "https://example.com/")
        let fromLocal = tab("d1", "data:text/html,hi", opener: "l")
        let fromRemote = tab("d2", "data:text/html,hi", opener: "r")
        let orphan = tab("d3", "data:text/html,hi")
        let tabs = [local, remote, fromLocal, fromRemote, orphan]
        #expect(BrowserMadeInVM.isMadeInVM(fromLocal, in: tabs))
        #expect(!BrowserMadeInVM.isMadeInVM(fromRemote, in: tabs))
        #expect(!BrowserMadeInVM.isMadeInVM(orphan, in: tabs))
        let blobLocal = tab("b1", "blob:http://localhost:3000/abc")
        let blobRemote = tab("b2", "blob:https://example.com/abc", opener: "r")
        #expect(BrowserMadeInVM.isMadeInVM(blobLocal, in: [blobLocal]))
        #expect(!BrowserMadeInVM.isMadeInVM(blobRemote, in: [remote, blobRemote]))
    }

    @Test func anOpenerLoopEnds() {
        let a = tab("a", "data:text/html,a", opener: "b")
        let b = tab("b", "data:text/html,b", opener: "a")
        #expect(!BrowserMadeInVM.isMadeInVM(a, in: [a, b]))
    }
}

@Suite struct BrowserAddressTests {
    @Test func addsHttpsWhenThereIsNoScheme() {
        #expect(BrowserAddress.normalize("example.com/a") == "https://example.com/a")
        #expect(BrowserAddress.normalize("  localhost:3000 ") == "https://localhost:3000")
        #expect(BrowserAddress.normalize("http://example.com") == "http://example.com")
        #expect(BrowserAddress.normalize("about:blank") == "about:blank")
    }

    @Test func refusesEmptyLongMultilineAndScripts() {
        #expect(BrowserAddress.normalize("   ") == nil)
        #expect(BrowserAddress.normalize("a\nb") == nil)
        #expect(BrowserAddress.normalize("javascript:alert(1)") == nil)
        #expect(BrowserAddress.normalize("JavaScript:alert(1)") == nil)
        #expect(
            BrowserAddress.normalize(String(repeating: "a", count: BrowserLimits.urlBytes)) == nil)
    }
}

@Suite struct BrowserFrameImageTests {
    @Test func aSmallJpegDecodes() throws {
        let image = try #require(BrowserFrameImage.decode(jpeg(width: 64, height: 32)))
        #expect(image.width == 64 && image.height == 32)
    }

    @Test func tooBigNotJpegAndEmptyAreRefused() {
        #expect(
            BrowserFrameImage.decode(jpeg(width: BrowserLimits.frameSide + 1, height: 8)) == nil)
        #expect(BrowserFrameImage.decode(jpeg(width: BrowserLimits.frameSide, height: 8)) != nil)
        #expect(BrowserFrameImage.decode(Data("not a picture".utf8)) == nil)
        #expect(BrowserFrameImage.decode(Data()) == nil)
    }
}

@MainActor @Suite struct BrowserPastePiecesTests {
    @Test func piecesStayInsideTheLimitAndKeepEveryCharacter() {
        let text = String(repeating: "é", count: 10)
        let pieces = RunBrowserModel.pieces(of: text, bytes: 7)
        #expect(pieces.joined() == text)
        #expect(pieces.allSatisfy { $0.utf8.count <= 7 })
        #expect(RunBrowserModel.pieces(of: "", bytes: 7).isEmpty)
    }
}

@MainActor @Suite struct RunBrowserModelTests {
    @Test func stateFillsTheModelAndFollowsTheAgent() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, connected: true, tabs: [tab("a"), tab("b")],
            agentTarget: "b")
        let model = makeModel(client)
        await model.refreshState()
        #expect(model.supported == true && model.viewTarget == "b" && model.followsAgent)
        #expect(model.agentInViewedTab)
        model.pick("a")
        #expect(model.viewTarget == "a" && !model.agentInViewedTab && !model.followsAgent)
        model.followAgent()
        #expect(model.viewTarget == "b")
    }

    @Test func aPopupBecomesTheViewAndClosingReturns() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        let model = makeModel(client)
        await model.refreshState()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a"), tab("p", opener: "a")],
            agentTarget: "a")
        await model.refreshState()
        #expect(model.viewTarget == "p")
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        await model.refreshState()
        #expect(model.viewTarget == "a" && model.followsAgent == false)
    }

    @Test func anUnsupportedRunHasNoTabsAndNoActions() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(runId: "r1", supported: false)
        let model = makeModel(client)
        await model.refreshState()
        #expect(model.supported == false && !model.canAct)
        await model.newTab()
        #expect(client.actions.isEmpty)
    }

    /// The rows of each poll are added in order and only the last 1000 stay.
    @Test func consoleKeepsTheLastThousandRows() async {
        let client = FakeBrowserClient()
        func rows(_ range: Range<Int>) -> [BrowserConsoleRow] {
            range.map {
                BrowserConsoleRow(
                    seq: $0, target: "a", level: "log", text: "m\($0)", url: "", line: 0, ts: 0)
            }
        }
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a",
            console: rows(0..<600))
        let model = makeModel(client)
        await model.refreshState()
        #expect(model.console.count == 600)
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a",
            console: rows(600..<1500))
        await model.refreshState()
        #expect(model.console.count == RunBrowserModel.consoleKept)
        #expect(model.console.first?.seq == 500 && model.console.last?.seq == 1499)
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        await model.refreshState()
        #expect(model.console.count == RunBrowserModel.consoleKept)
    }

    /// Every level shows by default; the filter keeps one level, and the rows
    /// themselves stay.
    @Test func consoleFilterShowsAllByDefault() async {
        let client = FakeBrowserClient()
        let levels = ["log", "info", "warning", "error", "debug", "error", "verbose"]
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a",
            console: levels.enumerated().map {
                BrowserConsoleRow(
                    seq: $0.offset, target: "a", level: $0.element, text: "m", url: "", line: 0,
                    ts: 0)
            })
        let model = makeModel(client)
        await model.refreshState()
        #expect(model.consoleFilter == .all)
        #expect(model.shownConsole.count == levels.count)
        model.consoleFilter = .error
        #expect(model.shownConsole.map(\.seq) == [3, 5])
        model.consoleFilter = .warn
        #expect(model.shownConsole.map(\.seq) == [2])
        model.consoleFilter = .log
        #expect(model.shownConsole.map(\.seq) == [0, 6])
        model.consoleFilter = .debug
        #expect(model.shownConsole.map(\.seq) == [4])
        model.consoleFilter = .info
        #expect(model.shownConsole.map(\.seq) == [1])
        #expect(model.console.count == levels.count)
        model.consoleFilter = .all
        #expect(model.shownConsole.count == levels.count)
    }

    /// The pane's size in points and the screen's scale go with the watch, at once
    /// the first time; a later size follows after the wait, and only the last of a burst.
    @Test func theViewportFollowsThePane() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        let model = makeModel(client)
        await model.refreshState()
        model.setViewSize(CGSize(width: 800.6, height: 500), scale: 2)
        await model.syncWatch()
        let first = try? #require(client.watches.last)
        #expect(first?.viewWidth == 800 && first?.viewHeight == 500 && first?.scale == 2)
        #expect(first?.maxWidth == 1600 && first?.maxHeight == 1000)
        model.setViewSize(CGSize(width: 700, height: 500), scale: 2)
        model.setViewSize(CGSize(width: 900, height: 600), scale: 2)
        for _ in 0..<20 { await Task.yield() }
        await model.syncWatch()
        #expect(client.watches.last?.viewWidth == 900)
        #expect(!client.watches.contains { $0.viewWidth == 700 })
    }

    /// Negative: the viewport stays within the wire's limits whatever the pane says.
    @Test func theViewportIsClamped() {
        let small = RunBrowserModel.viewport(CGSize(width: 3, height: 9000), scale: 7)
        #expect(small.width == BrowserLimits.viewMin && small.height == BrowserLimits.viewSide)
        #expect(small.scale == BrowserLimits.scaleMax)
        #expect(RunBrowserModel.viewport(CGSize(width: 100, height: 100), scale: 0).scale == 1)
    }

    /// The person can always click and type; Pause agent only holds the agent.
    @Test func inputGoesOutInOrderWithOrWithoutPause() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        let model = makeModel(client)
        await model.refreshState()
        model.setViewSize(CGSize(width: 640, height: 400))
        model.paste("hello")
        await model.settle()
        #expect(client.inputs.map(\.kind) == [.text])
        await model.takeControl()
        #expect(model.held && client.locks == [true])
        let before = client.inputs.count
        model.paste("hello")
        model.key(.init(macKeyCode: 0, characters: "a"), down: true)
        model.key(.init(macKeyCode: 0, characters: "a"), down: false)
        await model.settle()
        let sent = client.inputs.dropFirst(before)
        #expect(sent.map(\.kind) == [.text, .key, .key])
        #expect(sent.map(\.event) == ["", "keyDown", "keyUp"])
        #expect(client.inputs.allSatisfy { $0.target == "a" })
        model.releaseControl()
        await model.settle()
        #expect(!model.held && client.locks == [true, false])
    }

    /// Negative: when the daemon reports the lock released (the guest's channel ended or
    /// the host went quiet), the view stops saying the person holds it and sends no input.
    @Test func aLockTheGuestGaveBackEndsControl() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a", locked: true)
        let model = makeModel(client)
        await model.refreshState()
        model.setViewSize(CGSize(width: 640, height: 400))
        await model.takeControl()
        await model.refreshState()
        #expect(model.held && model.canSendInput)
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a", locked: false)
        await model.refreshState()
        #expect(!model.held && !model.locked && model.canSendInput)
        #expect(model.controlNote == RunBrowserText.controlLost && !model.showsRelease)
        // A new Take control clears the note.
        await model.takeControl()
        #expect(model.held && model.controlNote == nil)
    }

    /// Negative: a release the daemon did not take leaves the lock shown as
    /// held, with the error, and Release can be tried again.
    @Test func aFailedReleaseCanBeTriedAgain() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        let model = makeModel(client)
        await model.refreshState()
        await model.takeControl()
        client.failRelease = true
        model.releaseControl()
        await model.settle()
        #expect(model.held && model.showsRelease && model.actionError != nil)
        client.failRelease = false
        model.releaseControl()
        await model.settle()
        #expect(!model.held && !model.showsRelease && client.locks == [true, false, false])
    }

    /// Hiding the tab (closing it, its window or the app) gives the control back.
    @Test func hidingTheTabGivesControlBack() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        let model = makeModel(client)
        await model.refreshState()
        await model.takeControl()
        model.hide()
        await model.settle()
        #expect(!model.held && client.locks == [true, false])
    }

    @Test func aMouseClickIsScaledToThePage() async throws {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a", frameSeq: 1)
        client.frame = BrowserFrameRow(
            seq: 1, target: "a", width: 1280, height: 800, jpeg: jpeg(width: 1280, height: 800))
        let model = makeModel(client)
        await model.refreshState()
        model.setViewSize(CGSize(width: 640, height: 400))
        await model.syncWatch()
        await model.pollFrame()
        #expect(model.frameSize == CGSize(width: 1280, height: 800))
        await model.takeControl()
        model.mouse("mousePressed", at: CGPoint(x: 320, y: 200), button: "left", clickCount: 1)
        await model.settle()
        let row = try #require(client.inputs.first)
        #expect(row.x == 640 && row.y == 400 && row.button == "left" && row.clickCount == 1)
        // The picture is asked at the pane's own size (scale 1), with no rounding.
        #expect(client.watches.last?.maxWidth == 640 && client.watches.last?.maxHeight == 400)
        #expect(client.watches.last?.viewWidth == 640 && client.watches.last?.scale == 1)
    }

    @Test func aFrameOfAnotherTabOrAnOldOneIsNotShown() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a"), tab("b")], agentTarget: "a")
        let model = makeModel(client)
        await model.refreshState()
        client.frame = BrowserFrameRow(
            seq: 5, target: "b", width: 8, height: 8, jpeg: jpeg(width: 8, height: 8))
        await model.pollFrame()
        #expect(model.image == nil)
        client.frame = BrowserFrameRow(
            seq: 6, target: "a", width: 8, height: 8, jpeg: jpeg(width: 8, height: 8))
        await model.pollFrame()
        #expect(model.image != nil)
        await model.pollFrame()
        #expect(client.frameRequests == [0, 5, 6])
    }

    @Test func aBigPictureIsDroppedNotDecoded() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        let model = makeModel(client)
        await model.refreshState()
        client.frame = BrowserFrameRow(
            seq: 1, target: "a", width: 5000, height: 8,
            jpeg: jpeg(width: BrowserLimits.frameSide + 1, height: 8))
        await model.pollFrame()
        #expect(model.image == nil)
    }

    @Test func navigationActionsNameTheViewedTab() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        let model = makeModel(client)
        await model.refreshState()
        await model.navigate("example.com")
        await model.back()
        await model.forward()
        await model.reload()
        await model.newTab()
        await model.navigate("javascript:alert(1)")
        #expect(client.actions.map(\.kind) == [.navigate, .back, .forward, .reload, .new])
        #expect(client.actions[0].url == "https://example.com" && client.actions[0].target == "a")
        #expect(client.actions[4].target.isEmpty)
        #expect(model.actionError == RunBrowserText.badAddress)
    }

    @Test func theMostTabsStopsANewOne() async {
        let client = FakeBrowserClient()
        let many = (0..<BrowserLimits.tabs).map { tab("t\($0)") }
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: many, agentTarget: "t0")
        let model = makeModel(client)
        await model.refreshState()
        await model.newTab()
        #expect(client.actions.isEmpty && model.actionError == RunBrowserText.tooManyTabs)
    }

    @Test func hidingReleasesTheControlAndStopsPolling() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a")
        let model = makeModel(client, active: false)
        await model.refreshState()
        model.setRunActive(true)
        await model.takeControl()
        model.hide()
        await model.settle()
        #expect(!model.held && !model.isPolling && client.locks == [true, false])
    }

    @Test func pickingATabAlsoActivatesIt() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a"), tab("b")], agentTarget: "a")
        let model = makeModel(client)
        await model.refreshState()
        model.pick("b")
        await model.settle()
        #expect(client.actions.map(\.kind) == [.activate] && client.actions[0].target == "b")
        model.pick("nope")
        await model.settle()
        #expect(client.actions.count == 1)
    }

    @Test func aPageDialogHasTheHostAsTitleAndCappedText() async {
        let client = FakeBrowserClient()
        client.state = BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a", "https://shop.example.com/x")],
            agentTarget: "a",
            dialog: BrowserDialogRow(
                target: "a", id: "d1", dialogType: .confirm, message: "m", defaultPrompt: ""))
        let model = makeModel(client)
        await model.refreshState()
        #expect(model.dialogHost == "shop.example.com")
        #expect(RunBrowserText.dialogTitle(host: nil) == "A page")
        let long = String(repeating: "x", count: 900)
        #expect(RunBrowserText.dialogShown(long).count == RunBrowserText.dialogShownCharacters + 1)
        #expect(RunBrowserText.dialogShown("short") == "short")
    }

    private func chooser(_ id: String = "f1") -> BrowserFileChooserRow {
        BrowserFileChooserRow(target: "a", id: id, multiple: true, accept: "")
    }

    private func reply(
        chooser: BrowserFileChooserRow? = nil, selection: BrowserSelectionRow? = nil
    ) -> BrowserStateReply {
        BrowserStateReply(
            runId: "r1", supported: true, tabs: [tab("a")], agentTarget: "a",
            fileChooser: chooser, selection: selection)
    }

    @Test func thePersonAnswersTheFileChooserWithVMPaths() async {
        let client = FakeBrowserClient()
        client.state = reply(chooser: chooser())
        let model = makeModel(client)
        await model.refreshState()
        #expect(model.fileChooser?.id == "f1")
        await model.answerFileChooser(paths: ["/home/agent/Downloads/a.txt"])
        #expect(client.chooserAnswers.map(\.paths) == [["/home/agent/Downloads/a.txt"]])
        #expect(client.chooserAnswers[0].cancel == false && model.fileChooser == nil)
        client.state = reply(chooser: chooser("f2"))
        await model.refreshState()
        await model.answerFileChooser(paths: [])
        #expect(client.chooserAnswers[1].cancel)
    }

    @Test func aPromptTheAgentAnsweredFirstShowsANote() async {
        let client = FakeBrowserClient()
        client.state = reply(chooser: chooser())
        let model = makeModel(client)
        await model.refreshState()
        client.state = reply()
        await model.refreshState()
        #expect(model.fileChooser == nil && model.promptNote == RunBrowserText.agentAnswered)
        for _ in 0..<RunBrowserModel.noteReads + 1 { await model.refreshState() }
        #expect(model.promptNote == nil)
    }

    @Test func aPromptThePersonAnsweredShowsNoNote() async {
        let client = FakeBrowserClient()
        client.state = reply(chooser: chooser())
        let model = makeModel(client)
        await model.refreshState()
        await model.answerFileChooser(paths: [])
        client.state = reply()
        await model.refreshState()
        #expect(model.promptNote == nil)
    }

    @Test func aSecondAnswerGetsTheNoteInsteadOfAnError() async {
        let client = FakeBrowserClient()
        client.state = reply(chooser: chooser())
        let model = makeModel(client)
        await model.refreshState()
        client.answerFailure = "That browser request was already answered."
        await model.answerFileChooser(paths: ["/x"])
        #expect(model.promptNote == RunBrowserText.agentAnswered && model.actionError == nil)
        #expect(model.fileChooser == nil)
    }

    @Test func otherAnswerFailuresShowTheirText() async {
        let client = FakeBrowserClient()
        client.state = reply(chooser: chooser())
        let model = makeModel(client)
        await model.refreshState()
        client.answerFailure = "That path is not allowed."
        await model.answerFileChooser(paths: ["/etc/passwd"])
        #expect(model.actionError == "That path is not allowed." && model.promptNote == nil)
        #expect(model.fileChooser != nil)
    }

    @Test func copyPutsOnlyANewSelectionOnTheClipboard() async {
        let client = FakeBrowserClient()
        client.state = reply(selection: BrowserSelectionRow(seq: 1, target: "a", text: "old"))
        let model = makeModel(client)
        var copied: [String] = []
        model.writeClipboard = { copied.append($0) }
        await model.refreshState()
        #expect(copied.isEmpty)
        client.state = reply(selection: BrowserSelectionRow(seq: 2, target: "a", text: "new"))
        await model.copySelection()
        #expect(client.actions.map(\.kind) == [.copySelection] && copied == ["new"])
        await model.refreshState()
        #expect(copied == ["new"])
        client.state = reply(selection: BrowserSelectionRow(seq: 3, target: "a", text: "late"))
        await model.refreshState()
        #expect(copied == ["new"])
    }

    @Test func chooserPathsAreOnePerLineAndNeverEmpty() {
        #expect(BrowserChooserPaths.parse("  /a/b \n\n/c\n") == ["/a/b", "/c"])
        #expect(BrowserChooserPaths.parse(" \n ").isEmpty)
        #expect(BrowserChooserPaths.parse("/a\n/b", multiple: false) == ["/a"])
    }

    @Test func framesAreAskedNoFasterThanEveryHundredMilliseconds() {
        #expect(RunBrowserModel.frameInterval >= 0.1)
    }
}

/// The HTTP sign-in sheet. The VM gets a fake password; the real value goes only in the
/// secret call to the daemon.
@MainActor @Suite struct BrowserSignInTests {
    private func model(host: String, guestHosts: Set<String> = []) async
        -> (FakeBrowserClient, RunBrowserModel)
    {
        let client = FakeBrowserClient()
        var state = BrowserStateReply(runId: "r1", supported: true)
        state.auth = BrowserAuthRow(
            target: "T1", id: "a1", host: host, realm: "Staff", scheme: "basic")
        client.state = state
        let model = makeModel(client, guestHosts: guestHosts)
        await model.refreshState()
        return (client, model)
    }

    @Test func aRequestWaitsForThePerson() async {
        let (client, model) = await model(host: "intranet.example.com")
        await model.settle()
        #expect(model.auth?.id == "a1")
        #expect(client.authAnswers.isEmpty)
        model.cancelSignIn()
        await model.settle()
        await model.refreshState()
        #expect(model.auth == nil)
        #expect(client.authAnswers.map(\.cancel) == [true])
    }

    /// Negative: the real password is never in the answer to the VM.
    @Test func signInSendsAFakeToTheVM() async throws {
        let (client, model) = await model(host: "Intranet.Example.com")
        model.signIn(user: "kim", password: "Hunter2!x")
        await model.settle()
        let answer = try #require(client.authAnswers.first)
        let secret = try #require(client.secrets.first)
        #expect(!answer.cancel && answer.user == "kim")
        #expect(answer.password != "Hunter2!x" && answer.password.count == 9)
        #expect(!String(describing: answer).contains("Hunter2"))
        #expect(secret.fake == answer.password && secret.secret == "Hunter2!x")
        #expect(secret.host == "intranet.example.com" && secret.user == "kim")
        #expect(secret.target.isEmpty)
        #expect(!String(describing: secret).contains("Hunter2"))
        #expect(client.inputs.allSatisfy { !($0.text.contains("Hunter2")) })
    }

    /// Negative: a sign-in for a page made in the VM sends nothing.
    @Test func aVMHostSendsNothing() async {
        let (client, model) = await model(host: "localhost")
        model.signIn(user: "kim", password: "Hunter2!x")
        await model.settle()
        #expect(client.secrets.isEmpty && client.authAnswers.isEmpty)
        #expect(model.actionError == RunBrowserText.signInVM)
    }

    /// Negative (review gap 6): a sign-in on one of the guest's own addresses sends nothing,
    /// and a password under 8 characters sends nothing to the VM or the daemon.
    @Test func aGuestAddressOrAShortPasswordSendsNothing() async {
        let (client, first) = await model(host: "192.168.64.5", guestHosts: ["192.168.64.5"])
        first.signIn(user: "kim", password: "Hunter2!x")
        await first.settle()
        #expect(client.secrets.isEmpty && client.authAnswers.isEmpty)
        #expect(first.actionError == RunBrowserText.signInVM)
        let (client2, model2) = await model(host: "intranet.example.com")
        model2.signIn(user: "kim", password: "Hunt2!x")
        await model2.settle()
        #expect(client2.secrets.isEmpty && client2.authAnswers.isEmpty)
        #expect(model2.actionError == RunBrowserText.signInShort)
        #expect(model2.auth?.id == "a1")
    }

    /// When the daemon refuses the password, the VM's request is not answered and
    /// the sheet comes back on the next state read.
    @Test func aRefusedSecretBringsTheSheetBack() async {
        let (client, model) = await model(host: "intranet.example.com")
        client.secretFailure = "No sign-in request for that host waits now."
        model.signIn(user: "kim", password: "Hunter2!x")
        await model.settle()
        #expect(client.authAnswers.isEmpty)
        await model.refreshState()
        #expect(model.auth?.id == "a1")
    }
}

/// Secret typing. The page gets one fake character of `text` input per key; the real
/// value goes only to the daemon, and is zeroed after the hand-off.
/// Passwords typed in the page's own field. Each keystroke becomes a random
/// fake of its class, and the value so far is bound in the gateway before the key is sent.
@MainActor @Suite struct BrowserSecretTypingModelTests {
    private func held(
        _ url: String = "https://www.example.com/login", kind: BrowserFocusKind = .secret
    ) async -> (FakeBrowserClient, RunBrowserModel) {
        let client = FakeBrowserClient()
        var state = BrowserStateReply(runId: "r1", supported: true)
        state.tabs = [tab("T1", url)]
        state.agentTarget = "T1"
        state.focus = BrowserFocusRow(
            target: "T1", kind: kind, autocomplete: "",
            host: URLComponents(string: url)?.host ?? "",
            field: "f1")
        client.state = state
        let model = makeModel(client)
        await model.refreshState()
        await model.takeControl()
        await model.settle()
        return (client, model)
    }

    private func type(_ model: RunBrowserModel, _ text: String) {
        for ch in text {
            let s = String(ch)
            let code = BrowserKeyMap.printable.first { $0.value.plain == s.lowercased() }?.key ?? 0
            model.key(.init(macKeyCode: code, characters: s), down: true)
            model.key(.init(macKeyCode: code, characters: s), down: false)
        }
    }

    private func press(_ model: RunBrowserModel, _ code: UInt16, _ chars: String = "") {
        model.key(.init(macKeyCode: code, characters: chars), down: true)
        model.key(.init(macKeyCode: code, characters: chars), down: false)
    }

    private let real = "zqxjkvwyZ9!"

    /// Negative: no real character is in any row sent to the guest; each binding is the value
    /// so far, under one field id, and the page holds exactly the last fake.
    @Test func keysBecomeFakesAndBindingsGrow() async throws {
        let (client, model) = await held()
        let before = client.inputs.count
        type(model, real)
        await model.settle()
        #expect(model.holdsSecret && model.secretTypingCount == 11)
        let rows = Array(client.inputs[before...])
        let realKeys = ["KeyZ", "KeyQ", "KeyX", "KeyJ"]
        #expect(!rows.contains { $0.kind == .key && realKeys.contains($0.code) })
        let typed = rows.filter { $0.kind == .text }.map(\.text).joined()
        #expect(typed.count == 11)
        for part in ["zqxjkvwy", "Z9!", "zqx", "kvwy"] { #expect(!typed.contains(part)) }
        // (negative): nothing is bound while the person types.
        #expect(client.secrets.isEmpty)
        // every key row names the field and that it is secret.
        #expect(rows.allSatisfy { $0.field == "f1" && $0.secret == true })
        // The field was cleared before the first character (Control-A, Backspace).
        #expect(rows.first?.code == "KeyA" && rows.first?.modifiers == BrowserKeyMap.control)
        // The fake has the classes of the real value.
        let f = Array(typed.utf8)
        #expect(f[0] >= 0x61 && f[0] <= 0x7A && f[8] >= 0x41 && f[8] <= 0x5A)
        #expect(f[9] >= 0x30 && f[9] <= 0x39 && BrowserSecretTyping.others.contains(f[10]))
        press(model, 36, "\r")
        await model.settle()
        #expect(!model.holdsSecret && client.inputs.last?.key == "Enter")
        // The binding goes once, at the submit.
        let secrets = client.secrets
        #expect(secrets.count == 1 && secrets[0].secret == real && secrets[0].fake == typed)
        #expect(secrets[0].field?.count == 32)
        #expect(secrets.allSatisfy { $0.host == "www.example.com" && $0.target == "T1" })
    }

    /// Negative (order): every keystroke from the eighth on reaches the page only after its
    /// binding; Enter comes after the last binding.
    @Test func eachKeyWaitsForItsBinding() async {
        let (client, model) = await held()
        let before = client.calls.count
        type(model, "zqxjkvwyab")
        press(model, 36, "\r")
        await model.settle()
        let calls = Array(client.calls[before...])
        // Four clear rows, ten characters, then the binding, then Enter.
        #expect(
            calls == Array(repeating: "input", count: 14) + ["secret", "input", "input"])
    }

    /// Negative: a refused binding keeps its key from the page, clears the field and names
    /// no value.
    @Test func aRefusedBindingSendsNoKey() async {
        let (client, model) = await held()
        type(model, "zqxjkvw")
        await model.settle()
        let before = client.inputs.count
        client.secretFailure = "The typed password was refused."
        press(model, 36, "\r")
        await model.settle()
        let rows = Array(client.inputs[before...])
        #expect(!rows.contains { $0.key == "Enter" && $0.event != "keyUp" })
        #expect(rows.first?.code == "KeyA")
        #expect(!model.holdsSecret && model.secretTypingNote == RunBrowserText.secretRefused)
        #expect(!(model.actionError ?? "").contains("zqxj"))
    }

    /// Negative: a caret move clears the field in the page and drops its binding.
    @Test func aCaretMoveClears() async throws {
        let (client, model) = await held()
        type(model, "zqxjkvwyz")
        await model.settle()
        let before = client.inputs.count
        press(model, 123)
        await model.settle()
        #expect(!model.holdsSecret && model.secretTypingNote == RunBrowserText.typeAgain)
        let rows = Array(client.inputs[before...])
        #expect(rows.first?.code == "KeyA")
        #expect(!rows.contains { $0.key == "ArrowLeft" && $0.event != "keyUp" })
        let drop = try #require(client.secrets.last)
        #expect(drop.drop == true && drop.secret.isEmpty && drop.fake.isEmpty)
        #expect(drop.field == client.secrets.first?.field)
    }

    /// A click in the field ends the typing; typing again there clears it with the note.
    @Test func aClickThenTypingClearsWithNote() async {
        let (client, model) = await held()
        model.setViewSize(CGSize(width: 100, height: 100))
        type(model, "zq")
        model.mouse("mousePressed", at: CGPoint(x: 1, y: 1), button: "left", clickCount: 1)
        await model.settle()
        #expect(!model.holdsSecret)
        type(model, "x")
        await model.settle()
        #expect(model.secretTypingNote == RunBrowserText.typeAgain && model.secretTypingCount == 1)
        // The click bound what was typed; the new typing is not bound yet.
        #expect(client.secrets.map(\.secret) == ["zq"])
    }

    /// Gives the model a frame of T1, so a click reaches the page.
    private func showFrame(_ client: FakeBrowserClient, _ model: RunBrowserModel) async {
        client.state.frameSeq = 1
        client.frame = BrowserFrameRow(
            seq: 1, target: "T1", width: 100, height: 100, jpeg: jpeg(width: 100, height: 100))
        await model.refreshState()
        model.setViewSize(CGSize(width: 100, height: 100))
        await model.syncWatch()
        await model.pollFrame()
        // The state read gave the lock back (it was not held there); take it again.
        await model.takeControl()
        await model.settle()
        #expect(model.frameSize == CGSize(width: 100, height: 100) && model.canSendInput)
    }

    /// F4 negative: a click moves the focus to a password field and the guest reports it late,
    /// past the old 300 ms wait. The keys wait for the report that echoes the click, so no
    /// real character reaches the page.
    @Test func aLateFocusReportLetsNoRealCharacterThrough() async {
        let (client, model) = await held(kind: .text)
        await showFrame(client, model)
        client.autoEcho = false
        let before = client.inputs.count
        model.mouse("mousePressed", at: CGPoint(x: 1, y: 1), button: "left", clickCount: 1)
        model.mouse("mouseReleased", at: CGPoint(x: 1, y: 1), button: "left", clickCount: 1)
        type(model, real)
        let late = Task {
            try? await Task.sleep(for: .milliseconds(500))
            let n = client.inputs.last { $0.kind == .mouse }?.n ?? 0
            client.state.focus = BrowserFocusRow(
                target: "T1", kind: .secret, autocomplete: "", host: "", echo: n)
        }
        await late.value
        await model.settle()
        let rows = Array(client.inputs[before...])
        let realKeys = ["KeyZ", "KeyQ", "KeyX", "KeyJ", "KeyK", "KeyV", "KeyW", "KeyY", "Digit9"]
        #expect(!rows.contains { $0.kind == .key && realKeys.contains($0.code) })
        #expect(rows.filter { $0.kind == .text }.map(\.text).joined().count == real.count)
        #expect(model.secretTypingCount == real.count && client.secrets.isEmpty)
        // Every row is numbered, increasing.
        let numbers = client.inputs.map(\.n)
        #expect(numbers == numbers.sorted() && Set(numbers).count == numbers.count)
    }

    /// F4 negative: a report without the echo (an older guest) or with the echo of an earlier
    /// input releases no held key; after the wait the key is dropped with the note.
    @Test func aReportWithoutTheEchoReleasesNoKey() async {
        let (client, model) = await held(kind: .text)
        await showFrame(client, model)
        model.focusWait = .milliseconds(200)
        client.autoEcho = false
        let before = client.inputs.count
        model.mouse("mousePressed", at: CGPoint(x: 1, y: 1), button: "left", clickCount: 1)
        model.mouse("mouseReleased", at: CGPoint(x: 1, y: 1), button: "left", clickCount: 1)
        await model.settle()
        let release = client.inputs.last?.n ?? 0
        #expect(release > 1)
        for echo in [nil, release - 1] {
            client.state.focus = BrowserFocusRow(
                target: "T1", kind: .text, autocomplete: "", host: "", echo: echo)
            type(model, "a")
            await model.settle()
            #expect(!client.inputs[before...].contains { $0.kind == .key && $0.code == "KeyA" })
            #expect(model.secretTypingNote == RunBrowserText.typeAgain)
        }
        // The echo of the release lets the next key go.
        client.state.focus?.echo = release
        type(model, "a")
        await model.settle()
        #expect(client.inputs[before...].contains { $0.kind == .key && $0.code == "KeyA" })
    }

    /// Backspace takes the last character from both; below eight the binding is dropped.
    @Test func backspaceFollows() async {
        let (client, model) = await held()
        type(model, "zqxjkvwyz")
        press(model, 51, "\u{7f}")
        press(model, 51, "\u{7f}")
        await model.settle()
        #expect(client.inputs.filter { $0.key == "Backspace" && $0.event != "keyUp" }.count == 3)
        #expect(model.secretTypingCount == 7)
        press(model, 36, "\r")
        await model.settle()
        #expect(client.secrets.map(\.secret) == ["zqxjkvw"])
    }

    /// A paste at the end is typed character by character, each one bound first.
    @Test func pasteIsTypedPerCharacter() async {
        let (client, model) = await held()
        model.paste("zqxjkvwyZ9")
        await model.settle()
        #expect(client.secrets.isEmpty && model.secretTypingCount == 10)
        let typed = client.inputs.filter { $0.kind == .text }.map(\.text)
        #expect(
            typed.count == 10 && typed.allSatisfy { $0.count == 1 }
                && !typed.joined().contains("zqx"))
    }

    /// A short value (a CVC) is bound once, at the submit.
    @Test func aShortValueIsBoundOnSubmit() async {
        let (client, model) = await held()
        type(model, "123")
        press(model, 51, "\u{7f}")
        await model.settle()
        #expect(client.secrets.isEmpty)
        press(model, 36, "\r")
        await model.settle()
        #expect(client.secrets.map(\.secret) == ["12"])
    }

    /// Fix check N2 (negative): a field in a frame of another site than the page (one the
    /// agent may have laid over it) is not bound at the submit; the note names both sites.
    /// With Secret typing turned on in it, it is.
    @Test func aCrossSiteFieldIsBoundOnlyAfterTheToggle() async {
        let (client, model) = await held("https://bank.example.com/login")
        client.state.focus?.host = "evil.example"
        client.state.locked = true
        await model.refreshState()
        type(model, "zqxjkvwy")
        press(model, 36, "\r")
        await model.settle()
        #expect(client.secrets.isEmpty)
        #expect(
            model.secretTypingNote
                == RunBrowserText.crossSite(frame: "evil.example", page: "example.com"))
        model.setSecretOverride(true)
        type(model, "zqxjkvwy")
        press(model, 36, "\r")
        await model.settle()
        #expect(client.secrets.map(\.host) == ["evil.example"])
    }

    /// B (missing test 2): the focus leaves the password field with no move of the
    /// person (the agent focused another input). The next keys are dropped, never sent real,
    /// until the person clicks.
    @Test func aFocusMoveByScriptMidTypingHoldsKeys() async {
        let (client, model) = await held()
        type(model, "zq")
        await model.settle()
        client.state.focus = BrowserFocusRow(
            target: "T1", kind: .text, autocomplete: "", host: "www.example.com",
            echo: 1_000_000, field: "f2")
        client.state.locked = true
        await model.refreshState()
        let before = client.inputs.count
        type(model, "xj")
        await model.settle()
        let rows = Array(client.inputs[before...])
        #expect(!rows.contains { $0.kind == .key && ["KeyX", "KeyJ"].contains($0.code) })
        #expect(!rows.contains { $0.kind == .text })
        #expect(model.secretHold && model.secretTypingNote == RunBrowserText.typeAgain)
        #expect(!model.holdsSecret)
        // The person's click ends the hold.
        model.mouse("mousePressed", at: CGPoint(x: 1, y: 1), button: "left", clickCount: 1)
        await model.settle()
        #expect(!model.secretHold)
    }

    /// (missing test 1, app side): the guest says it dropped keys. Later keys are
    /// held, not sent real into the new field.
    @Test func aDroppedReportHoldsKeys() async {
        let (client, model) = await held(kind: .text)
        client.state.focus = BrowserFocusRow(
            target: "T1", kind: .text, autocomplete: "", host: "www.example.com",
            echo: 1_000_000, field: "f2", dropped: true)
        client.state.locked = true
        await model.refreshState()
        let before = client.inputs.count
        type(model, "z")
        await model.settle()
        #expect(!client.inputs[before...].contains { $0.code == "KeyZ" })
        #expect(model.secretHold)
    }

    /// Review C1 (missing test 3, app side): the person's "Secret typing" toggle makes a field
    /// that reads as text get fakes, until the focus leaves it.
    @Test func theSecretTypingToggleForcesFakes() async {
        let (client, model) = await held(kind: .text)
        model.setSecretOverride(true)
        let before = client.inputs.count
        type(model, "zq")
        await model.settle()
        let rows = Array(client.inputs[before...])
        #expect(!rows.contains { $0.kind == .key && ["KeyZ", "KeyQ"].contains($0.code) })
        #expect(rows.filter { $0.kind == .text }.count == 2)
        #expect(rows.allSatisfy { $0.secret == true })
        // Negative: without the toggle the same field gets real keys.
        let (plainClient, plain) = await held(kind: .text)
        type(plain, "z")
        await plain.settle()
        #expect(plainClient.inputs.contains { $0.code == "KeyZ" && $0.secret == nil })
    }

    /// (missing test 7): an Option character as the first character is typed
    /// as a fake, never as its key; a key-up after Return names no real key.
    @Test func optionFirstAndKeyUpAfterReturnSendNoRealKey() async {
        let (client, model) = await held()
        let before = client.inputs.count
        let l = BrowserKeyMap.printable.first { $0.value.plain == "l" }?.key ?? 0
        model.key(.init(macKeyCode: l, characters: "@", option: true), down: true)
        model.key(.init(macKeyCode: l, characters: "@", option: true), down: false)
        let z = BrowserKeyMap.printable.first { $0.value.plain == "z" }?.key ?? 0
        model.key(.init(macKeyCode: z, characters: "z"), down: true)
        model.key(.init(macKeyCode: 36, characters: "\r"), down: true)
        await model.settle()
        client.state.focus = BrowserFocusRow(
            target: "T1", kind: .text, autocomplete: "", host: "www.example.com",
            echo: 1_000_000, field: "f2")
        client.state.locked = true
        await model.refreshState()
        model.key(.init(macKeyCode: z, characters: "z"), down: false)
        model.key(.init(macKeyCode: 36, characters: "\r"), down: false)
        await model.settle()
        let rows = Array(client.inputs[before...])
        #expect(!rows.contains { $0.kind == .key && ["KeyL", "KeyZ"].contains($0.code) })
        #expect(rows.filter { $0.kind == .text }.count == 2)
        #expect(client.secrets.last?.secret == "@z")
    }

    /// Negative: the page's own script sends it to another host while the person
    /// types. The typing is discarded with a note and the binding dropped; later keys bind
    /// nothing for the first host.
    @Test func aRedirectDuringTypingDiscardsIt() async throws {
        let (client, model) = await held("https://evil.example/login")
        type(model, "zqxjkvwy")
        await model.settle()
        var state = client.state
        state.tabs = [tab("T1", "https://bank.example.com/login")]
        state.focus = BrowserFocusRow(target: "T1", kind: .text, autocomplete: "", host: "")
        state.locked = true
        client.state = state
        await model.refreshState()
        await model.settle()
        #expect(!model.holdsSecret && model.secretTypingNote == RunBrowserText.secretTypingLeft)
        let drop = try #require(client.secrets.last)
        #expect(drop.drop == true && drop.host == "evil.example")
        let count = client.secrets.count
        type(model, "kvwy")
        await model.settle()
        #expect(client.secrets.count == count)
    }

    /// Negative: in a field that is not secret the keys go as keys, and nothing is bound.
    @Test func aTextFieldIsNotChanged() async {
        let (client, model) = await held(kind: .text)
        type(model, "abc")
        await model.settle()
        #expect(client.inputs.contains { $0.kind == .key && $0.code == "KeyA" })
        #expect(client.secrets.isEmpty && !model.holdsSecret)
    }

    /// Negative: a password typed on a page made in the VM gets a fake bound to no site,
    /// and nothing goes to the daemon.
    @Test func aVMPageSendsNothing() async {
        let (client, model) = await held("http://localhost:3000/")
        type(model, "zqxjkvwy")
        await model.settle()
        #expect(model.secretTypingUnbound)
        press(model, 36, "\r")
        await model.settle()
        #expect(client.secrets.isEmpty && !model.holdsSecret)
        #expect(!client.inputs.contains { $0.text.contains("zqxj") })
    }

    /// Releasing control zeroes the value.
    @Test func releaseZeroes() async {
        let (_, model) = await held()
        type(model, "zqxjkvwy")
        await model.settle()
        model.releaseControl()
        await model.settle()
        #expect(!model.holdsSecret)
    }

    /// Protected off: keys pass as keys, and the warning shows once per host.
    @Test func protectedOffPassesKeys() async {
        let (client, model) = await held()
        model.isProtected = false
        #expect(model.protectionWarning != nil)
        model.dismissProtectionWarning()
        model.isProtected = true
        model.isProtected = false
        #expect(model.protectionWarning == nil)
        type(model, "ab")
        await model.settle()
        #expect(client.inputs.contains { $0.code == "KeyA" } && client.secrets.isEmpty)
    }
}

@Suite struct BrowserSecretTypingTests {
    @Test func theFakeHasTheShapeAndEachKeyItsOwnDraw() {
        var draws = 0
        var typing = BrowserSecretTyping(host: "example.com") { n in
            draws += 1
            return draws % n
        }
        let fake = typing.type("aZ9!~ q")
        #expect(fake?.count == 7 && draws == 7)
        let f = Array(fake!.utf8)
        #expect(f[0] >= 0x61 && f[0] <= 0x7A && f[1] >= 0x41 && f[1] <= 0x5A)
        #expect(f[2] >= 0x30 && f[2] <= 0x39 && BrowserSecretTyping.others.contains(f[3]))
        #expect(!String(describing: typing).contains("aZ9"))
        #expect(typing.type("\u{1}") == nil && typing.type("é") == nil && typing.count == 7)
        // A repeated character takes a new draw each time.
        let again = typing.type("aa")
        #expect(draws == 9 && again.map { Array($0.utf8) }.map { $0[0] != $0[1] } == true)
        #expect(
            !BrowserSecretTyping.others.contains(0x22) && !BrowserSecretTyping.others.contains(0x5C)
        )
    }

    @Test func bindingStartsAtOne() {
        var typing = BrowserSecretTyping(host: "example.com")
        #expect(typing.binding() == nil)
        _ = typing.type("1")
        #expect(typing.binding()?.secret == "1" && typing.binding()?.fake == typing.fakeText)
        typing.zero()
        #expect(typing.isZeroed && typing.fakeText.isEmpty)
        var vm = BrowserSecretTyping(host: "")
        _ = vm.type("password1")
        #expect(vm.binding() == nil)
        #expect(BrowserSecretTyping.newField() != BrowserSecretTyping.newField())
    }
}
