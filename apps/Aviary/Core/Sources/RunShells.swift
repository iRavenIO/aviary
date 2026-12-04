import AviaryKit
import Foundation
import Observation

// The shell terminals of the Terminal tab (ruling J3): shells in a Running run's VM, each in a
// tab of its own, below the agent's terminal.
//
// The guest's output is untrusted. It reaches the screen only through `TerminalLink`, which
// removes the title, clipboard and link strings, and the view's delegate ignores titles again.
// A tab's name is set by the app or the person only, never by the guest.

/// The shell terminals of every run, kept while the app runs (ruling J3). Looking at another run
/// keeps them; the end of a run closes and removes them.
@MainActor @Observable public final class RunShells {
    /// The state of one shell.
    public enum State: Equatable, Sendable {
        /// The daemon is asked for the shell.
        case opening
        case open
        /// The shell ended by itself. Its tab stays with `endedLine` until it is closed.
        case ended
        /// The shell could not open, or the guest refused it. The text is shown as it is.
        case failed(String)
    }

    /// One shell of a run. `id` is unique in the app.
    public struct Shell: Identifiable, Equatable, Sendable {
        public let id: Int
        public internal(set) var name: String
        public internal(set) var state: State
    }

    /// The longest name of a tab, in characters.
    nonisolated public static let maxNameLength = 40
    /// The share of the height the part may take: a fifth to four fifths (ruling J3).
    nonisolated public static let shareRange: ClosedRange<Double> = 0.2...0.8
    /// The part's share when a run first shows it.
    /// Spec is silent: the first share. Four tenths keeps the agent's terminal the larger one.
    nonisolated public static let defaultShare = 0.4
    /// The line of a shell that ended by itself (ruling J3).
    nonisolated public static let endedLine = "Shell ended."
    /// The size a shell opens at before its screen has told its own (rows and columns each 1 to
    /// 1000, ruling J2).
    /// Spec is silent: the size before the first screen size. The usual 24 by 80.
    nonisolated public static let defaultSize = (rows: 24, columns: 80)
    nonisolated static let sizeRange = 1...1000
    /// The output kept for a screen that is made again, as when the person comes back from
    /// another run. The oldest bytes go first.
    nonisolated static let replayLimit = 256 * 1024

    private struct RunPart {
        var shells: [Shell] = []
        var selected: Int?
        var shown = false
        var share = RunShells.defaultShare
        var renaming: Int?
        var draft = ""
        /// The last screen size a shell of this run told, as rows and columns.
        var size: (rows: Int, columns: Int)?
    }

    /// The output of one shell and the screen that shows it now.
    private final class Screen {
        var replay: [UInt8] = []
        var chunks = 0
        var sink: ((Data) -> Void)?
        /// Takes the guest's checked OSC 52 texts; it must pass them through a
        /// `TerminalClipboardGate` (ruling L9). Texts with no screen connected are dropped.
        var clipboardSink: ((String) -> Void)?
        var token: UUID?
    }

    private var parts: [String: RunPart] = [:]
    @ObservationIgnored private let client: (any ShellClient)?
    @ObservationIgnored private var links: [Int: TerminalLink] = [:]
    @ObservationIgnored private var tasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var screens: [Int: Screen] = [:]
    @ObservationIgnored private var owners: [Int: String] = [:]
    @ObservationIgnored private var nextId = 1

    public init(client: (any ShellClient)?) {
        self.client = client
    }

    /// True when the app has a daemon to ask for shells.
    public var hasClient: Bool { client != nil }

    // MARK: Reading

    public func shells(of runId: String) -> [Shell] { parts[runId]?.shells ?? [] }

    public func selected(in runId: String) -> Int? { parts[runId]?.selected }

    public func isShown(_ runId: String) -> Bool { parts[runId]?.shown ?? false }

    public func share(of runId: String) -> Double { parts[runId]?.share ?? Self.defaultShare }

    /// The shell whose name is being typed, if any.
    public func renaming(in runId: String) -> Int? { parts[runId]?.renaming }

    public func renameDraft(in runId: String) -> String { parts[runId]?.draft ?? "" }

    /// The guarded output kept for a shell, as text. For previews and tests.
    public func screenText(of id: Int) -> String {
        String(decoding: screens[id]?.replay ?? [], as: UTF8.self)
    }

    // MARK: The part

    /// Shows or hides the run's part. Showing it for a run that is not Running does nothing.
    /// The first show with no shell opens `bash 1`. Hiding keeps the shells.
    public func toggle(runId: String, state: RunState) {
        var part = parts[runId] ?? RunPart()
        if part.shown {
            part.shown = false
            parts[runId] = part
            return
        }
        guard state == .running else { return }
        part.shown = true
        parts[runId] = part
        if part.shells.isEmpty { addShell(runId: runId) }
    }

    /// Sets the part's share of the height, kept between a fifth and four fifths.
    public func setShare(_ share: Double, runId: String) {
        guard share.isFinite else { return }
        var part = parts[runId] ?? RunPart()
        part.share = min(max(share, Self.shareRange.lowerBound), Self.shareRange.upperBound)
        parts[runId] = part
    }

    public func select(_ id: Int, runId: String) {
        guard var part = parts[runId], part.shells.contains(where: { $0.id == id }) else { return }
        part.selected = id
        parts[runId] = part
    }

    // MARK: Opening and closing

    /// Opens a new shell in the run's VM in a new tab, named `bash <n>` with the smallest number
    /// that no tab of the run has. A refusal, the ninth shell's included, stays in the tab as
    /// its text.
    public func addShell(runId: String) {
        guard let client else { return }
        var part = parts[runId] ?? RunPart()
        let id = nextId
        nextId += 1
        part.shells.append(
            Shell(id: id, name: Self.nextDefaultName(part.shells.map(\.name)), state: .opening))
        part.selected = id
        let size = part.size ?? Self.defaultSize
        parts[runId] = part
        owners[id] = runId
        screens[id] = Screen()
        tasks[id] = Task { [weak self] in
            do {
                let link = try await client.openShell(
                    runId: runId, rows: size.rows, columns: size.columns)
                guard let self, !Task.isCancelled, self.owners[id] != nil else {
                    link.close()
                    return
                }
                self.links[id] = link
                self.setState(.open, of: id)
                // The screen may have told a new size while the shell was opening.
                if let now = self.parts[runId]?.size, now != size {
                    link.resize(cols: now.columns, rows: now.rows)
                }
                let clipboard = Task { @MainActor [weak self] in
                    for await text in link.clipboard { self?.screens[id]?.clipboardSink?(text) }
                }
                for await data in link.output { self.received(data, for: id) }
                clipboard.cancel()
                guard !Task.isCancelled else { return }
                self.finished(id, link: link)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.tasks[id] = nil
                self.setState(.failed(Self.text(error)), of: id)
            }
        }
    }

    /// Closes a tab and ends its shell, with no question (ruling J3).
    public func close(_ id: Int, runId: String) {
        guard var part = parts[runId], let index = part.shells.firstIndex(where: { $0.id == id })
        else { return }
        end(id)
        part.shells.remove(at: index)
        if part.selected == id {
            part.selected =
                part.shells.isEmpty ? nil : part.shells[min(index, part.shells.count - 1)].id
        }
        if part.renaming == id {
            part.renaming = nil
            part.draft = ""
        }
        parts[runId] = part
    }

    /// The run's state changed. A run that has ended closes and removes all its shells. A run on
    /// standby keeps them: its VM keeps them and the daemon wakes it (ruling J2).
    public func update(runId: String, state: RunState) {
        guard parts[runId] != nil, !Self.keepsShells(state) else { return }
        removeAll(runId)
    }

    /// The run list changed: every run that is gone or has ended loses its shells.
    public func sync(runs: [RunSummary]) {
        let states = Dictionary(runs.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        for runId in Array(parts.keys) {
            guard let state = states[runId], Self.keepsShells(state) else {
                removeAll(runId)
                continue
            }
        }
    }

    /// Spec is silent: standby. A run on standby is still live and its shells stay open in the
    /// daemon (ruling J2: the run's end closes them), so the app keeps their tabs too.
    static func keepsShells(_ state: RunState) -> Bool { state == .running || state == .paused }

    private func removeAll(_ runId: String) {
        for shell in parts[runId]?.shells ?? [] { end(shell.id) }
        parts[runId] = nil
    }

    private func end(_ id: Int) {
        tasks.removeValue(forKey: id)?.cancel()
        links.removeValue(forKey: id)?.close()
        screens[id] = nil
        owners[id] = nil
    }

    // MARK: Renaming

    public func beginRename(_ id: Int, runId: String) {
        guard var part = parts[runId], let shell = part.shells.first(where: { $0.id == id })
        else { return }
        part.renaming = id
        part.draft = shell.name
        parts[runId] = part
    }

    public func setRenameDraft(_ text: String, runId: String) {
        guard var part = parts[runId], part.renaming != nil else { return }
        part.draft = text
        parts[runId] = part
    }

    /// Return: the typed name is kept when it is valid, else the old one stays.
    public func commitRename(runId: String) {
        guard var part = parts[runId], let id = part.renaming else { return }
        let draft = part.draft
        part.renaming = nil
        part.draft = ""
        parts[runId] = part
        rename(id, runId: runId, to: draft)
    }

    /// Escape: the old name stays.
    public func cancelRename(runId: String) {
        guard var part = parts[runId], part.renaming != nil else { return }
        part.renaming = nil
        part.draft = ""
        parts[runId] = part
    }

    /// Renames a tab. Returns false, and keeps the old name, when the cleaned name is empty or
    /// longer than 40 characters.
    @discardableResult
    public func rename(_ id: Int, runId: String, to raw: String) -> Bool {
        guard let name = Self.cleanName(raw), var part = parts[runId],
            let index = part.shells.firstIndex(where: { $0.id == id })
        else { return false }
        part.shells[index].name = name
        parts[runId] = part
        return true
    }

    /// The name with control characters removed and spaces trimmed; nil when it is not 1 to 40
    /// characters long.
    public static func cleanName(_ raw: String) -> String? {
        var scalars = String.UnicodeScalarView()
        scalars.append(
            contentsOf: raw.unicodeScalars.filter { $0.properties.generalCategory != .control })
        let name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maxNameLength).contains(name.count) else { return nil }
        return name
    }

    /// `bash <n>` with the smallest n from 1 that no name in `names` uses.
    public static func nextDefaultName(_ names: [String]) -> String {
        let used = Set(
            names.compactMap { name -> Int? in
                guard name.hasPrefix("bash ") else { return nil }
                let digits = name.dropFirst(5)
                guard let n = Int(digits), n > 0, String(n) == digits else { return nil }
                return n
            })
        var n = 1
        while used.contains(n) { n += 1 }
        return "bash \(n)"
    }

    // MARK: The screen

    /// Connects a screen to a shell: it gets the output kept so far, then the new output. A
    /// later screen replaces the earlier one. Returns the token for `disconnectScreen`. The
    /// guest's OSC 52 texts go to `onClipboard`, which must pass them through a
    /// `TerminalClipboardGate` (ruling L9).
    public func connectScreen(
        _ id: Int, onOutput: @escaping (Data) -> Void,
        onClipboard: ((String) -> Void)? = nil
    ) -> UUID? {
        guard let screen = screens[id] else { return nil }
        let token = UUID()
        screen.token = token
        screen.sink = onOutput
        screen.clipboardSink = onClipboard
        if !screen.replay.isEmpty { onOutput(Data(screen.replay)) }
        return token
    }

    public func disconnectScreen(_ id: Int, token: UUID) {
        guard let screen = screens[id], screen.token == token else { return }
        screen.sink = nil
        screen.clipboardSink = nil
        screen.token = nil
    }

    /// Keys from the person, to the shell.
    public func send(_ bytes: [UInt8], to id: Int) { links[id]?.send(bytes) }

    /// The screen's size in cells. Kept for the next shell of the run, and sent now.
    public func resize(_ id: Int, cols: Int, rows: Int) {
        guard Self.sizeRange.contains(cols), Self.sizeRange.contains(rows),
            let runId = owners[id], var part = parts[runId]
        else { return }
        part.size = (rows, cols)
        parts[runId] = part
        links[id]?.resize(cols: cols, rows: rows)
    }

    private func received(_ data: Data, for id: Int) {
        guard let screen = screens[id] else { return }
        screen.chunks += 1
        screen.replay.append(contentsOf: data)
        if screen.replay.count > Self.replayLimit {
            screen.replay.removeFirst(screen.replay.count - Self.replayLimit)
        }
        screen.sink?(data)
    }

    private func finished(_ id: Int, link: TerminalLink) {
        guard links[id] === link else { return }
        links[id] = nil
        tasks[id] = nil
        if link.exitStatus == nil, let screen = screens[id],
            let refusal = Self.refusal(screen.replay, chunks: screen.chunks)
        {
            setState(.failed(refusal), of: id)
        } else {
            setState(.ended, of: id)
        }
    }

    /// Spec is silent: how the app tells the guest's refusal from a shell's output, as the link
    /// joins stderr to the output. A refusal is one stderr frame with a plain sentence and then
    /// the end, with no exit frame (ruling J1). So: no exit status, one chunk of at most 1024
    /// bytes, no escape, ending with a full stop. Its control characters are removed.
    static func refusal(_ bytes: [UInt8], chunks: Int) -> String? {
        guard chunks == 1, bytes.count <= 1024, !bytes.contains(0x1B) else { return nil }
        let text = String(decoding: bytes, as: UTF8.self)
        let plain = String(
            String.UnicodeScalarView(
                text.unicodeScalars.map {
                    $0.properties.generalCategory == .control ? " " : $0
                })
        ).trimmingCharacters(in: .whitespaces)
        guard plain.hasSuffix(".") else { return nil }
        return plain
    }

    private func setState(_ state: State, of id: Int) {
        guard let runId = owners[id], var part = parts[runId],
            let index = part.shells.firstIndex(where: { $0.id == id })
        else { return }
        part.shells[index].state = state
        parts[runId] = part
    }

    private static func text(_ error: any Error) -> String {
        (error as? AviaryError)?.message ?? error.localizedDescription
    }

    // MARK: Previews

    /// For render tests: a run's part with shells that have no link, each with its screen text.
    public func setPreview(
        runId: String, shells: [(name: String, state: State, text: String)],
        selected: Int = 0, shown: Bool = true, renaming: Int? = nil, draft: String = ""
    ) {
        var part = RunPart()
        for item in shells {
            let id = nextId
            nextId += 1
            part.shells.append(Shell(id: id, name: item.name, state: item.state))
            let screen = Screen()
            screen.replay = Array(item.text.utf8)
            screens[id] = screen
            owners[id] = runId
        }
        if part.shells.indices.contains(selected) { part.selected = part.shells[selected].id }
        part.shown = shown
        if let renaming, part.shells.indices.contains(renaming) {
            part.renaming = part.shells[renaming].id
            part.draft = draft
        }
        parts[runId] = part
    }
}
