import AppKit
import AviaryKit
import Foundation
import Observation

/// Files dropped on the open run's page, or pasted in its Terminal tab, go into the run's VM
/// (ruling I3). The daemon copies them into the run's inbox (ruling I2); a file that lies in the
/// run's project folder is not copied, because the guest has the project at the same path. The
/// guest paths are then typed into the run's terminal as one pasted text, with no line end, so
/// the person sends it. The terminal hands its "type this text" closure in with `connect`.
@MainActor @Observable public final class RunFileDrop {
    public enum Phase: Equatable, Sendable {
        case idle
        /// Files are being copied into the run; the number of them.
        case copying(Int)
        /// A refusal or an error, as one line.
        case failed(String)
    }

    /// What a paste offers (ruling I3).
    public enum PasteContent: Equatable, Sendable {
        /// File URLs: they go into the run.
        case files([URL])
        /// A picture with no text, as PNG or TIFF data: it goes into the run as
        /// `pasted-image.png`.
        case image(Data)
        /// Anything else: the terminal pastes it as text, as it always did.
        case text
    }

    public static let notRunning = "The run is not running."
    public static let stillCopying = "Files are still being copied."
    public static let badAnswer = "The daemon gave an unexpected answer."
    /// The name a pasted picture gets.
    public nonisolated static let pastedImageName = "pasted-image.png"
    /// Spec is silent: how long text waits for the terminal before it is dropped.
    public static let pendingLifetime: TimeInterval = 30
    /// The longest guest path the daemon may answer, in bytes (review finding 9).
    public static let maxGuestPathBytes = 120

    public private(set) var phase = Phase.idle
    /// True while a drag of files is over the page.
    public var isTargeted = false
    /// True from a drop or paste until its paths are typed or it failed.
    public private(set) var busy = false
    /// Text that waits for the terminal of this run: the files were taken while no terminal was
    /// attached. It goes when the run leaves Running, the page goes, or after
    /// `pendingLifetime`.
    public var pendingText: String? {
        guard let pending, now().timeIntervalSince(pending.since) <= Self.pendingLifetime else {
            return nil
        }
        return pending.text
    }

    public let runId: String
    /// The run's working folder on the Mac, which the guest has at the same path. Spec is
    /// silent: `RunSummary` carries no project root, so the working folder stands for the
    /// project folder (review finding 4); a project file outside it is copied, the safe side.
    public let projectPath: String
    private let client: (any FileImportClient)?
    private let temporaryRoot: URL
    private let maxImageBytes: Int64
    private let now: () -> Date
    private var pending: (text: String, since: Date)?
    private var typer: (@MainActor (String) -> Void)?
    private var typerToken: UUID?
    private var task: Task<Void, Never>?

    /// `temporaryRoot` is where a pasted picture is written, in a new private folder.
    public init(
        runId: String, projectPath: String, client: (any FileImportClient)?,
        temporaryRoot: URL = FileManager.default.temporaryDirectory,
        maxImageBytes: Int64 = FileImportLimits.maxFileBytes,
        now: @escaping () -> Date = Date.init
    ) {
        self.runId = runId
        self.projectPath = projectPath
        self.client = client
        self.temporaryRoot = temporaryRoot
        self.maxImageBytes = maxImageBytes
        self.now = now
    }

    /// For tests and previews: a model already in a phase.
    public convenience init(runId: String, projectPath: String, phase: Phase) {
        self.init(runId: runId, projectPath: projectPath, client: nil)
        self.phase = phase
    }

    // MARK: The terminal

    /// The terminal of run `runId` hands in how it types a pasted text. Text that waited for
    /// this run is typed now. The token takes the closure away again with `disconnect`. A
    /// terminal of another run gets nothing.
    @discardableResult
    public func connect(runId: String, typer: @escaping @MainActor (String) -> Void) -> UUID? {
        guard runId == self.runId else { return nil }
        let token = UUID()
        self.typer = typer
        typerToken = token
        if let text = pendingText { typer(text) }
        pending = nil
        return token
    }

    /// The terminal of `token` went away. An old token does nothing.
    public func disconnect(_ token: UUID) {
        guard typerToken == token else { return }
        typer = nil
        typerToken = nil
    }

    /// Drops text that waits: the run left Running, or the person left the run.
    public func dropPending() { pending = nil }

    // MARK: Drop and paste

    /// A drop on the page. Runs in the background; `settle` waits for it.
    public func drop(_ urls: [URL], running: Bool) {
        task = Task { await take(urls, running: running) }
    }

    /// A paste in the Terminal tab. Returns false when the pasteboard holds text (or nothing the
    /// run takes), so the terminal pastes it as before; true when the files or the picture were
    /// taken.
    public func paste(from pasteboard: NSPasteboard, running: Bool) -> Bool {
        switch Self.content(of: pasteboard) {
        case .text:
            return false
        case .files(let urls):
            task = Task { await take(urls, running: running) }
            return true
        case .image(let data):
            task = Task { await takeImage(data, running: running) }
            return true
        }
    }

    /// Waits for the last drop or paste to end.
    public func settle() async { await task?.value }

    /// Takes `urls` into the run, in their order, and types the paths.
    public func take(_ urls: [URL], running: Bool) async {
        guard !urls.isEmpty else { return }
        guard !busy else { return fail(Self.stillCopying) }
        busy = true
        defer { busy = false }
        await takeWhileBusy(urls, running: running)
    }

    /// Writes a pasted picture as `pasted-image.png` into a new private folder, takes it into
    /// the run and removes the folder again. A picture over the file limit is refused before
    /// it is written.
    public func takeImage(_ data: Data, running: Bool) async {
        guard !busy else { return fail(Self.stillCopying) }
        guard running else { return fail(Self.notRunning) }
        busy = true
        defer { busy = false }
        let root = temporaryRoot
        let limit = maxImageBytes
        let written = await Task.detached { Self.writePicture(data, under: root, limit: limit) }
            .value
        switch written {
        case .failure(let refusal):
            fail(refusal.text)
        case .success(let file):
            await takeWhileBusy([file], running: running)
            let folder = file.deletingLastPathComponent()
            await Task.detached { try? FileManager.default.removeItem(at: folder) }.value
        }
    }

    private func takeWhileBusy(_ urls: [URL], running: Bool) async {
        guard running else { return fail(Self.notRunning) }
        guard urls.count <= FileImportLimits.maxFiles else {
            return fail("At most \(FileImportLimits.maxFiles) files can be taken at once.")
        }
        let project = projectPath
        // The file checks touch the disk (a volume that is gone can hang): not on the main
        // thread.
        let checked = await Task.detached { Self.items(for: urls, project: project) }.value
        let items: [Item]
        switch checked {
        case .success(let list): items = list
        case .failure(let refusal): return fail(refusal.text)
        }
        let copies = items.compactMap { if case .copy(let url) = $0 { url } else { nil } }
        var guestPaths: [String] = []
        if !copies.isEmpty {
            guard let client else {
                return fail("The files cannot be taken because the daemon is not reachable.")
            }
            phase = .copying(copies.count)
            do {
                guestPaths = try await client.importFiles(runId: runId, files: copies)
            } catch {
                return fail((error as? AviaryError)?.message ?? error.localizedDescription)
            }
            guard guestPaths.count == copies.count, guestPaths.allSatisfy(Self.isGuestPath)
            else { return fail(Self.badAnswer) }
        }
        var next = guestPaths.makeIterator()
        let paths = items.map { item -> String in
            switch item {
            case .project(let path): return path
            case .copy: return next.next() ?? ""
            }
        }
        phase = .idle
        type(Self.pasteText(paths))
    }

    // MARK: Rules

    /// What a paste offers: file URLs first; else a picture (PNG or TIFF) when there is no
    /// text; else text. A text that names a file (`file:///...`) is text.
    public static func content(of pasteboard: NSPasteboard) -> PasteContent {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
            !urls.isEmpty
        {
            return .files(urls)
        }
        if pasteboard.string(forType: .string) == nil {
            if let png = pasteboard.data(forType: .png) { return .image(png) }
            if let tiff = pasteboard.data(forType: .tiff) { return .image(tiff) }
        }
        return .text
    }

    /// True for a path the daemon may answer (ruling I2): `/mnt/share/inbox/`, a counter, `-`,
    /// and a name of letters, digits, `.`, `-` and `_`, at most `maxGuestPathBytes` bytes.
    public static func isGuestPath(_ path: String) -> Bool {
        let prefix = "/mnt/share/inbox/"
        guard path.utf8.count <= maxGuestPathBytes, path.hasPrefix(prefix) else { return false }
        let rest = path.dropFirst(prefix.count)
        guard let dash = rest.firstIndex(of: "-") else { return false }
        let counter = rest[..<dash]
        let name = rest[rest.index(after: dash)...]
        guard !counter.isEmpty, counter.unicodeScalars.allSatisfy(digitScalars.contains),
            !name.isEmpty, name != ".", name != "..",
            name.unicodeScalars.allSatisfy(nameScalars.contains)
        else { return false }
        return true
    }

    /// The text typed for `paths`: each path quoted for the shell, separated by one space, no
    /// line end. Control and format characters never reach the terminal.
    public static func pasteText(_ paths: [String]) -> String {
        paths.map { quote(clean($0)) }.joined(separator: " ")
    }

    /// A path as is when it holds only letters, digits, `/`, `.`, `-` and `_`; else in single
    /// quotes, a single quote inside written as `'\''`.
    public static func quote(_ path: String) -> String {
        let plain = !path.isEmpty && path.unicodeScalars.allSatisfy { plainScalars.contains($0) }
        if plain { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `text` without control characters (C0, DEL, C1), format characters and line or
    /// paragraph separators.
    public nonisolated static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isUnsafe($0) }))
    }

    /// The path the guest has for `url` when the file lies inside `project`, else nil. Both
    /// paths are standardised and their links resolved; a path that only starts with the same
    /// letters (`/a/proj-2` against `/a/proj`) is outside. The answer starts with the project
    /// path as given, since the guest has the project at that path. Resolving the links also gives
    /// the file system's letter case, so a path in another case is typed in the project's case.
    public nonisolated static func projectPath(for url: URL, project: String) -> String? {
        guard url.isFileURL, project.hasPrefix("/") else { return nil }
        let root = URL(fileURLWithPath: project, isDirectory: true).standardizedFileURL
        let resolvedRoot = root.resolvingSymlinksInPath().path
        let resolvedFile = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard let rest = remainder(of: resolvedFile, under: resolvedRoot) else { return nil }
        let base = root.path == "/" ? "" : root.path
        return base + "/" + rest
    }

    // MARK: Inside

    private enum Item: Sendable {
        /// A file of the project: its own path is typed.
        case project(String)
        /// A file to copy into the run's inbox.
        case copy(URL)
    }

    private struct Refusal: Error {
        let text: String
    }

    private nonisolated static let plainScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/.-_")
    private nonisolated static let nameScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
    private nonisolated static let digitScalars = CharacterSet(charactersIn: "0123456789")

    private nonisolated static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// The part of `path` below `root`, or nil when `path` is not below it.
    private nonisolated static func remainder(of path: String, under root: String) -> Substring? {
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix), path.count > prefix.count else { return nil }
        return path.dropFirst(prefix.count)
    }

    private nonisolated static func items(for urls: [URL], project: String) -> Result<
        [Item], Refusal
    > {
        var items: [Item] = []
        for url in urls {
            switch item(for: url, project: project) {
            case .success(let item): items.append(item)
            case .failure(let refusal): return .failure(refusal)
            }
        }
        return .success(items)
    }

    private nonisolated static func item(for url: URL, project: String) -> Result<Item, Refusal> {
        guard url.isFileURL else {
            return .failure(Refusal(text: "Only files on this Mac can be taken."))
        }
        let standard = url.standardizedFileURL
        let name = shortName(standard)
        var isFolder: ObjCBool = false
        guard
            FileManager.default.fileExists(
                atPath: standard.resolvingSymlinksInPath().path, isDirectory: &isFolder)
        else {
            return .failure(Refusal(text: "The file was not found: \(name)."))
        }
        if isFolder.boolValue {
            return .failure(Refusal(text: "A folder cannot be taken: \(name)."))
        }
        let inside = projectPath(for: standard, project: project)
        // Under the project by its text but outside once its links are resolved: a link in the
        // project (the guest can make one) leads elsewhere on the Mac (review finding 5).
        if inside == nil, project.hasPrefix("/") {
            let root = URL(fileURLWithPath: project, isDirectory: true).standardizedFileURL.path
            if remainder(of: standard.path, under: root) != nil {
                return .failure(Refusal(text: "The file leads outside the project: \(name)."))
            }
        }
        // A project file whose path holds a character that may not be typed is copied instead:
        // the daemon gives its copy a plain name.
        if let inside, clean(inside) == inside {
            return .success(.project(inside))
        }
        return .success(.copy(standard))
    }

    /// Converts a TIFF to PNG when needed and writes it into a new private folder (mode 0700).
    /// The folder is removed again when the write fails.
    private nonisolated static func writePicture(_ data: Data, under root: URL, limit: Int64)
        -> Result<URL, Refusal>
    {
        let tooLarge = Refusal(text: "The picture is larger than \(limit / 1_000_000) MB.")
        guard Int64(data.count) <= limit else { return .failure(tooLarge) }
        let pngSignature = Data([0x89, 0x50, 0x4E, 0x47])
        var png = data
        if !data.starts(with: pngSignature) {
            guard let rep = NSBitmapImageRep(data: data),
                let converted = rep.representation(using: .png, properties: [:])
            else { return .failure(Refusal(text: "The picture could not be read.")) }
            png = converted
        }
        guard Int64(png.count) <= limit else { return .failure(tooLarge) }
        let folder = root.appendingPathComponent(
            "aviary-paste-\(UUID().uuidString)", isDirectory: true)
        let cannotWrite = Refusal(text: "The picture could not be written.")
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        } catch {
            return .failure(cannotWrite)
        }
        let file = folder.appendingPathComponent(pastedImageName)
        do {
            try png.write(to: file, options: .withoutOverwriting)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return .failure(cannotWrite)
        }
        return .success(file)
    }

    /// The last part of a file's name, fit for one line on the page.
    private nonisolated static func shortName(_ url: URL) -> String {
        let name = clean(url.lastPathComponent)
        return name.count > 80 ? String(name.prefix(80)) + "..." : name
    }

    private func fail(_ text: String) {
        let line = Self.clean(
            text.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " "))
        phase = .failed(line.trimmingCharacters(in: .whitespaces))
    }

    /// Types `text` now, or keeps it for the terminal of this run. A second text while one
    /// waits is joined to it with a space.
    private func type(_ text: String) {
        guard !text.isEmpty else { return }
        if let typer {
            typer(text)
        } else if let waiting = pendingText {
            pending = (waiting + " " + text, now())
        } else {
            pending = (text, now())
        }
    }
}

extension RunFileDrop.Phase {
    /// The line the page shows, or nil.
    public var line: String? {
        switch self {
        case .idle: return nil
        case .copying(let count):
            return count == 1 ? "Copying 1 file..." : "Copying \(count) files..."
        case .failed(let text): return text
        }
    }
}
