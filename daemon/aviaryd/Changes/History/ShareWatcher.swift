import AviaryKit
import AviaryStorage
import AviaryWorkspace
import CoreServices
import Darwin
import Foundation

/// One settled change of a path in the shared workspace folder.
public struct ShareChange: Sendable, Equatable {
    public let runId: RunID
    /// The path below the share root, `/` separated.
    public let path: String
    /// What the path holds now. `.skipped` is never passed on.
    public let file: ShareFile
    public let hints: FileEventHints
}

/// Watches the shared workspace folder of one run with FSEvents and passes on each settled
/// change (ruling E70).
///
/// Events of a path are held for `debounce` (500 ms) and merged. Then the path is read with
/// `ShareFileReader`, so a link, a special file or a path that leaves the share is never read.
/// Paths with a `.git` part and paths that `Exclusions` keeps out are never read.
/// When the system says events were lost (`MustScanSubDirs`, a dropped event, a changed root),
/// the folder is walked and each file whose content hash differs from the last one seen is
/// passed on, and so is each file that has gone. The watcher writes nothing to the folder.
///
/// Everything runs on one serial queue, and so does `sink`: do not call `stop()` from `sink`.
public final class ShareWatcher: @unchecked Sendable {
    public typealias Sink = @Sendable (ShareChange) -> Void

    /// The longest folder depth a walk follows.
    static let maxDepth = 64
    /// The most files one walk looks at.
    static let maxWalkFiles = 200_000
    /// The most paths whose last hash is remembered.
    static let maxKnown = 200_000

    /// True once `stop()` was called, readable from any thread.
    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
        func clear() { lock.withLock { value = false } }
    }

    /// Stopped, or about to be: checked by every step that can take long.
    private var halted: Bool { stopped || stopping.isSet }

    private enum Known: Equatable {
        case hash(String)
        case gone
    }

    private struct Pending {
        var hints: FileEventHints
        var item: DispatchWorkItem
    }

    public let runId: RunID
    private let root: URL
    private let realRoot: String
    private let exclusions: Exclusions
    private let debounce: TimeInterval
    private let cap: Int
    private let sink: Sink
    private let queue = DispatchQueue(label: "app.aviary.share-watcher")

    // Touched on `queue` only.
    private var stream: FSEventStreamRef?
    private var pending: [String: Pending] = [:]
    private var pendingScans: [String: DispatchWorkItem] = [:]
    private var known: [String: Known] = [:]
    private var startedAt = Date()
    private var stopped = false
    /// Set by `stop()` before it waits for the queue, so a scan that is running sees the stop
    /// and ends early (review M1). Never cleared once set, except by `start()`.
    private let stopping = StopFlag()

    public init(
        root: URL, runId: RunID, exclusions: Exclusions,
        debounce: TimeInterval = 0.5, cap: Int = FileVersionStore.maxStoredFileBytes,
        sink: @escaping Sink
    ) {
        self.root = root
        self.realRoot = Self.realPath(root.path)
        self.runId = runId
        self.exclusions = exclusions
        self.debounce = debounce
        self.cap = cap
        self.sink = sink
    }

    /// The path with every link resolved, as FSEvents reports it (`/private/var`, not `/var`).
    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    deinit { precondition(stream == nil, "ShareWatcher deallocated while running") }

    // MARK: Start and stop

    public func start() throws {
        try queue.sync {
            guard stream == nil else { return }
            let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
                guard let info else { return }
                let watcher = Unmanaged<ShareWatcher>.fromOpaque(info).takeUnretainedValue()
                let list = unsafeBitCast(paths, to: CFArray.self) as? [String] ?? []
                for index in 0..<min(count, list.count) {
                    watcher.handle(eventPath: list[index], flags: flags[index])
                }
            }
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passRetained(self).toOpaque(), retain: nil,
                release: { info in
                    if let info { Unmanaged<ShareWatcher>.fromOpaque(info).release() }
                }, copyDescription: nil)
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
            guard
                let made = FSEventStreamCreate(
                    nil, callback, &context, [realRoot] as CFArray,
                    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05, flags)
            else {
                Unmanaged<ShareWatcher>.fromOpaque(context.info!).release()
                throw AviaryError(.invalidState, message: "Can't watch the shared folder.")
            }
            FSEventStreamSetDispatchQueue(made, queue)
            guard FSEventStreamStart(made) else {
                FSEventStreamInvalidate(made)
                FSEventStreamRelease(made)
                throw AviaryError(.invalidState, message: "Can't start watching the shared folder.")
            }
            stream = made
            stopped = false
            stopping.clear()
            startedAt = Date()
        }
    }

    /// Stops the stream and drops every change that is still waiting.
    public func stop() {
        stopping.set()
        queue.sync {
            stopped = true
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
            stream = nil
            for entry in pending.values { entry.item.cancel() }
            for item in pendingScans.values { item.cancel() }
            pending = [:]
            pendingScans = [:]
        }
    }

    /// Asks for a walk of the whole folder, as after lost events.
    public func rescan() {
        queue.async { [self] in scheduleScan("") }
    }

    // MARK: Events

    private func handle(eventPath: String, flags: FSEventStreamEventFlags) {
        guard !halted, let relative = relativePath(of: eventPath) else { return }
        let lost = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
        let isFolder = flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0
        if flags & lost != 0 || isFolder {
            // A folder that arrives, moves or goes can bring many files with one event.
            let moves = FSEventStreamEventFlags(
                kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                    | kFSEventStreamEventFlagItemRenamed)
            if flags & lost != 0 || flags & moves != 0 { scheduleScan(relative) }
            return
        }
        var hints: FileEventHints = []
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated) != 0 {
            hints.insert(.created)
        }
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved) != 0 {
            hints.insert(.removed)
        }
        submit(relative: relative, hints: hints)
    }

    /// The path below the root, or nil for the root itself or a path outside it.
    func relativePath(of eventPath: String) -> String? {
        // No `standardizingPath`: it drops `/private` only while the path exists, so a path
        // that was just removed would not match the root.
        for base in [realRoot, root.path] {
            if eventPath == base { return "" }
            guard eventPath.hasPrefix(base + "/") else { continue }
            let relative = String(eventPath.dropFirst(base.count + 1))
            guard (try? ShareFileReader.validatedParts(relative)) != nil else { return nil }
            return relative
        }
        return nil
    }

    /// Notes a change of `relative`. The path is read `debounce` seconds after the last note.
    func submit(relative: String, hints: FileEventHints) {
        queue.async { [self] in
            guard !halted, !relative.isEmpty else { return }
            var merged = hints
            if let old = pending[relative] {
                old.item.cancel()
                merged.formUnion(old.hints)
            }
            let item = DispatchWorkItem { [self] in fire(relative: relative) }
            pending[relative] = Pending(hints: merged, item: item)
            queue.asyncAfter(deadline: .now() + debounce, execute: item)
        }
    }

    private func scheduleScan(_ relative: String) {
        pendingScans[relative]?.cancel()
        let item = DispatchWorkItem { [self] in
            pendingScans[relative] = nil
            scan(relative: relative)
        }
        pendingScans[relative] = item
        queue.asyncAfter(deadline: .now() + debounce, execute: item)
    }

    // MARK: Reading

    /// True for a path the watcher never reads: a `.git` part, or an excluded path.
    func isIgnored(_ relative: String, isFolder: Bool = false) -> Bool {
        // By byte, as the reader does: a `/` hidden in one `Character` must not hide a part.
        for part in relative.utf8.split(separator: UInt8(ascii: "/"))
        where String(decoding: part, as: UTF8.self).lowercased() == ".git" {
            return true
        }
        return exclusions.reason(forPath: relative, isFolder: isFolder) != nil
    }

    private func fire(relative: String) {
        let hints = pending.removeValue(forKey: relative)?.hints ?? []
        guard !halted, !isIgnored(relative) else { return }
        report(relative: relative, hints: hints)
    }

    private func report(relative: String, hints: FileEventHints) {
        guard !halted else { return }
        let file: ShareFile
        do {
            file = try ShareFileReader.read(root: root, relative: relative, cap: cap)
        } catch {
            return
        }
        switch file {
        case .skipped:
            return
        case .absent:
            if known[relative] == .gone { return }
            remember(relative, .gone)
        case .regular(_, let hash, _):
            if known[relative] == .hash(hash) { return }
            remember(relative, .hash(hash))
        }
        sink(ShareChange(runId: runId, path: relative, file: file, hints: hints))
    }

    private func remember(_ relative: String, _ value: Known) {
        if known[relative] == nil && known.count >= Self.maxKnown { return }
        known[relative] = value
    }

    // MARK: Rescan by hash

    private func scan(relative: String) {
        guard !halted else { return }
        var seen = Set<String>()
        var budget = Self.maxWalkFiles
        let base = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { return }
        defer { Darwin.close(base) }
        var start = base
        var opened: [Int32] = []
        defer { for fd in opened { Darwin.close(fd) } }
        if !relative.isEmpty {
            guard let parts = try? ShareFileReader.validatedParts(relative) else { return }
            for part in parts {
                let next = openat(start, part, ShareFileReader.folderFlags)
                if next < 0 {
                    start = -1
                    break
                }
                opened.append(next)
                start = next
            }
        }
        if start >= 0, !isIgnored(relative, isFolder: true) || relative.isEmpty {
            walk(folder: start, relative: relative, depth: 0, seen: &seen, budget: &budget)
        }
        // A path that was seen before and is no longer in the walked folder has gone.
        let prefix = relative.isEmpty ? "" : relative + "/"
        for (path, value) in known where value != .gone && path.hasPrefix(prefix) {
            if !seen.contains(path), !halted { report(relative: path, hints: .removed) }
        }
    }

    private func walk(
        folder: Int32, relative: String, depth: Int, seen: inout Set<String>, budget: inout Int
    ) {
        guard depth <= Self.maxDepth, !halted else { return }
        let copy = dup(folder)
        guard copy >= 0, let dir = fdopendir(copy) else {
            if copy >= 0 { Darwin.close(copy) }
            return
        }
        defer { closedir(dir) }
        var names: [String] = []
        // At most `budget` names are read: a folder of millions of entries costs no more.
        while names.count < max(budget, 1), let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        for name in names.sorted() {
            guard budget > 0, !halted else { return }
            let path = relative.isEmpty ? name : relative + "/" + name
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                if isIgnored(path, isFolder: true) { continue }
                let child = openat(folder, name, ShareFileReader.folderFlags)
                guard child >= 0 else { continue }
                walk(folder: child, relative: path, depth: depth + 1, seen: &seen, budget: &budget)
                Darwin.close(child)
            case S_IFREG:
                if isIgnored(path) { continue }
                budget -= 1
                seen.insert(path)
                // A file never seen is passed on only when it changed since the watcher
                // began; the rest of the project is the baseline.
                if known[path] == nil {
                    let modified = Date(
                        timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                            + Double(info.st_mtimespec.tv_nsec) / 1e9)
                    if modified < startedAt.addingTimeInterval(-1) { continue }
                }
                report(relative: path, hints: [])
            default:
                continue
            }
        }
    }
}
