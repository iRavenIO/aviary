import AviaryKit
import AviaryWorkspace
import CoreServices
import Darwin
import Foundation

/// One Mac folder of a run and the copy of it the run started from (ruling L7).
public struct MacCopyFolder: Sendable, Equatable {
    /// The Mac's folder, absolute: the project folder or a further folder.
    public var mac: String
    /// The run's copy of it: `runs/<run-id>/baseline` for the project, the clone
    /// `vms/<vm-id>/share/volumes/<n>` for a further folder.
    public var baseline: URL
    /// The run's workspace of this folder, when Mac changes are brought into it (next version
    /// plan, E4, `run.filesystem.syncFromMac`). Nil: the folder is only compared.
    public var workspace: URL?

    public init(mac: String, baseline: URL, workspace: URL? = nil) {
        self.mac = mac
        self.baseline = baseline
        self.workspace = workspace
    }
}

/// The clock and the timer of the watcher, injected so tests can step the time.
public protocol MacCopyTimer: Sendable {
    /// Seconds on a clock that only moves forward.
    func now() -> Double
    /// Runs `work` once, `seconds` from now, on any thread.
    func after(_ seconds: Double, _ work: @escaping @Sendable () -> Void)
}

/// The system's clock and a dispatch timer.
public struct SystemMacCopyTimer: MacCopyTimer {
    public init() {}
    public func now() -> Double { ProcessInfo.processInfo.systemUptime }
    public func after(_ seconds: Double, _ work: @escaping @Sendable () -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + max(0, seconds), execute: work)
    }
}

/// Watches the Mac's copy of a run's folders while the run is active and tells when it differs
/// from the copy the run started from (ruling L7, amendment C39).
///
/// FSEvents names the paths that changed. At most once per `interval` (60 seconds, the first notice at once) the watcher
/// compares each of them with the baseline (`MacCopyCompare`: size and time, then content for
/// files up to 1 MiB) and sends one `MacCopyChange` when the set of differing files changed
/// since the last notice, a notice of count 0 when every file went back to its baseline. `.git`,
/// the VM-local folder names and the run's excluded paths are never looked at.
///
/// Bounds: at most `maxTracked` differing paths are kept. Past that, and after a burst of more
/// than `maxTracked` paths, the watcher walks the folders instead (at most `maxWalkEntries`
/// entries per walk) and counts what differs; the count is then "at least". The watcher never
/// follows a link, never opens a special file.
///
/// Sync (next version plan, E4): for a folder that names its `workspace`, each pass (at most
/// every `syncInterval`, 2 seconds) plans every differing file with `MacSyncPlan` and brings it
/// in with `MacSyncWriter`: the workspace and the baseline take the Mac's state when the agent
/// has not touched the file, only the baseline when the workspace already equals the Mac, and
/// nothing for a file changed on both sides, which the notice lists in `conflicts`. Nothing is
/// written once the watcher stops. The notice then counts only what the person still has to
/// look at (conflicts and skipped paths) and keeps its own `interval`. Without a workspace the
/// watcher writes nothing.
///
/// A pass never writes while the change service writes the run's project or baseline
/// (`MacSyncGate`, stage E review S1): the path is kept and evaluated again at the next pass.
/// A pass looks only at the paths FSEvents named, the paths a folder event names and the paths
/// left for a retry; a walk of every folder runs at most once per `interval`, also when the
/// tracked set overflowed (review S2). A walk that stops at `maxWalkEntries` marks the notice
/// `incomplete`. A path whose write failed is tried again at the next passes, at most
/// `maxRetries` times (review N3).
///
/// Everything runs on one serial queue, and so does `sink`.
public final class MacCopyWatcher: @unchecked Sendable {
    public typealias Sink = @Sendable (MacCopyChange) -> Void

    /// The most differing paths that are kept.
    public static let defaultMaxTracked = 10_000
    /// The shortest time between two notices of a run: the first is sent at once, a later one
    /// carries the newest state and goes out when this time is up (a trailing send).
    public static let defaultInterval = 60.0
    /// The shortest time between two sync passes (next version plan, E4).
    public static let defaultSyncInterval = 2.0
    /// The most entries one walk looks at, over all folders.
    static let maxWalkEntries = 200_000
    /// The longest folder depth a walk follows.
    static let maxDepth = 64
    /// How often a failed write of one path is tried again before it waits for an event.
    static let maxRetries = 3

    struct Key: Hashable, Comparable {
        var folder: Int
        var path: String
        static func < (left: Key, right: Key) -> Bool {
            (left.folder, left.path) < (right.folder, right.path)
        }
    }

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    public let runId: RunID
    let folders: [MacCopyFolder]
    private let realRoots: [String]
    private let exclusions: Exclusions
    private let vmLocal: Set<String>
    /// Folder names left out at any depth, as build output the project's git ignores. The
    /// watcher does not run `git` and the run's exclusions hold no ignore rule, so this is a fixed list.
    private static let buildOutputNames: Set<String> = [
        ".build", "build", "node_modules", "target", "deriveddata", ".git", "dist", ".next",
        "__pycache__",
    ]
    private let interval: Double
    private let syncInterval: Double
    private let settle: Double
    private let maxTracked: Int
    private let timer: any MacCopyTimer
    private let sink: Sink
    /// Closed while the change service writes the run's project or baseline (review S1).
    private let gate: MacSyncGate?
    /// The folders the writer never reads or writes (review N1), as for the change service.
    private let forbidden: [FolderIdentity]
    /// For tests: the faults of the writers made at `start`.
    var writerFaults: (work: FaultPoint, base: FaultPoint) = (.none, .none)
    /// For tests: the most entries one walk looks at. Set before `start`.
    var walkLimit = MacCopyWatcher.maxWalkEntries
    /// How many walks of every folder ran (tests read it with `walks`).
    private var walkCount = 0
    private let queue = DispatchQueue(label: "app.aviary.mac-copy-watcher")

    // Touched on `queue` only.
    private var stream: FSEventStreamRef?
    private var macFDs: [Int32?] = []
    private var baseFDs: [Int32?] = []
    /// The workspace of each folder that syncs, and its writer; nil for the others.
    private var workFDs: [Int32?] = []
    private var writers: [MacSyncWriter?] = []
    /// Files brought in since the start.
    private var synced = 0
    /// Paths a pass found changed on both sides. Only those still in `changed` are listed.
    private var conflicts = Set<Key>()
    private var lastPassAt: Double?
    /// When the last walk of every folder ran (review S2).
    private var lastWalkAt: Double?
    /// True when the last walk stopped at `maxWalkEntries` (review S2).
    private var walkCut = false
    /// Paths a pass could not finish: evaluated again at the next pass (reviews S1, N3).
    private var retry = Set<Key>()
    /// The failed writes of each path in `retry`.
    private var attempts: [Key: Int] = [:]
    private var sendScheduled = false
    private var pending = Set<Key>()
    private var pendingScans = Set<Key>()
    private var rescanAll = false
    private var changed = Set<Key>()
    /// All differing files the last full walk counted, when more than `changed` holds.
    private var total = 0
    private var overflow = false
    private var lastSent: MacCopyChange
    private var lastSentAt: Double?
    private var scheduled = false
    private var running = false
    private let stopping = StopFlag()

    private var halted: Bool { !running || stopping.isSet }
    private var syncing: Bool { folders.contains { $0.workspace != nil } }

    /// - Parameters:
    ///   - interval: the shortest time between two notices.
    ///   - settle: the wait after the first change before a notice, so a save settles.
    public init(
        runId: RunID, folders: [MacCopyFolder], exclusions: Exclusions,
        vmLocalNames: [String] = [], interval: Double = MacCopyWatcher.defaultInterval,
        syncInterval: Double = MacCopyWatcher.defaultSyncInterval, settle: Double = 0.5,
        maxTracked: Int = MacCopyWatcher.defaultMaxTracked,
        timer: any MacCopyTimer = SystemMacCopyTimer(), gate: MacSyncGate? = nil,
        forbidden: [FolderIdentity] = [], sink: @escaping Sink
    ) {
        self.runId = runId
        self.folders = folders
        self.realRoots = folders.map { Self.realPath($0.mac) }
        self.exclusions = exclusions
        self.vmLocal = Set(vmLocalNames.map { $0.lowercased() })
        self.interval = interval
        self.syncInterval = syncInterval
        self.settle = settle
        self.maxTracked = max(1, maxTracked)
        self.timer = timer
        self.gate = gate
        self.forbidden = forbidden
        self.sink = sink
        self.lastSent = MacCopyChange(runId: runId.rawValue, count: 0, paths: [])
    }

    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: Start and stop

    /// Opens the folders and starts the FSEvents stream. `watchFileSystem: false` is for tests
    /// that feed events by hand.
    public func start(watchFileSystem: Bool = true) throws {
        try queue.sync {
            guard !running else { return }
            var macs: [Int32?] = []
            var bases: [Int32?] = []
            var works: [Int32?] = []
            var made: [MacSyncWriter?] = []
            func closeAll() {
                for fd in (macs + bases + works).compactMap({ $0 }) { Darwin.close(fd) }
            }
            for folder in folders {
                let mac = open(folder.mac, MacCopyCompare.folderFlags)
                let base = open(folder.baseline.path, MacCopyCompare.folderFlags)
                macs.append(mac >= 0 ? mac : nil)
                bases.append(base >= 0 ? base : nil)
                guard mac >= 0, base >= 0 else {
                    closeAll()
                    throw AviaryError(
                        .invalidState, message: "Can't open \(folder.mac) or the run's copy of it.")
                }
                guard let workspace = folder.workspace else {
                    works.append(nil)
                    made.append(nil)
                    continue
                }
                let work = open(workspace.path, MacCopyCompare.folderFlags)
                works.append(work >= 0 ? work : nil)
                guard work >= 0,
                    var writer = Self.writer(
                        mac: (folder.mac, mac), base: (folder.baseline.path, base),
                        work: (workspace.path, work), forbidden: forbidden)
                else {
                    closeAll()
                    throw AviaryError(
                        .invalidState, message: "Can't open the run's workspace of \(folder.mac).")
                }
                writer.workFault = writerFaults.work
                writer.baseFault = writerFaults.base
                made.append(writer)
            }
            if watchFileSystem && !folders.isEmpty {
                do {
                    stream = try makeStream()
                } catch {
                    closeAll()
                    throw error
                }
            }
            macFDs = macs
            baseFDs = bases
            workFDs = works
            writers = made
            running = true
        }
    }

    /// The writer of one folder. Each root is opened again by `ProjectRoot` and must be the
    /// folder the watcher opened (same device and inode), so a folder swapped in between is
    /// refused, and so is a forbidden folder on any side (review N1).
    private static func writer(
        mac: (String, Int32), base: (String, Int32), work: (String, Int32),
        forbidden: [FolderIdentity]
    ) -> MacSyncWriter? {
        func root(_ side: (String, Int32)) -> ProjectRoot? {
            var info = stat()
            guard fstat(side.1, &info) == 0 else { return nil }
            return try? ProjectRoot(
                path: side.0, expected: FolderIdentity(info), forbidden: forbidden)
        }
        guard let macRoot = root(mac), let baseRoot = root(base), let workRoot = root(work)
        else { return nil }
        return MacSyncWriter(mac: macRoot, base: baseRoot, work: workRoot)
    }

    private func makeStream() throws -> FSEventStreamRef {
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<MacCopyWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: CFArray.self) as? [String] ?? []
            for index in 0..<min(count, list.count) {
                watcher.handle(eventPath: list[index], flags: flags[index])
            }
        }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(self).toOpaque(), retain: nil,
            release: { info in
                if let info { Unmanaged<MacCopyWatcher>.fromOpaque(info).release() }
            }, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
        guard
            let made = FSEventStreamCreate(
                nil, callback, &context, realRoots as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, flags)
        else {
            Unmanaged<MacCopyWatcher>.fromOpaque(context.info!).release()
            throw AviaryError(.invalidState, message: "Can't watch the Mac's folders.")
        }
        FSEventStreamSetDispatchQueue(made, queue)
        guard FSEventStreamStart(made) else {
            FSEventStreamInvalidate(made)
            FSEventStreamRelease(made)
            throw AviaryError(.invalidState, message: "Can't start watching the Mac's folders.")
        }
        return made
    }

    /// Ends the stream; no notice is sent once this returns. Safe to repeat.
    public func stop() {
        stopping.set()
        queue.sync {
            running = false
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
            stream = nil
            for fd in (macFDs + baseFDs + workFDs).compactMap({ $0 }) { Darwin.close(fd) }
            macFDs = []
            baseFDs = []
            workFDs = []
            writers = []
            pending = []
            pendingScans = []
            retry = []
            attempts = [:]
        }
    }

    /// The newest notice sent and the project folder's three roots, for `takeMacVersion`
    /// (next version plan, E6). Nil once stopped, or when the project folder is not synced.
    public func takeTarget() -> (notice: MacCopyChange, roots: MacSyncRoots)? {
        queue.sync {
            guard !halted, let folder = folders.first, let workspace = folder.workspace,
                let mac = macFDs.first ?? nil, let base = baseFDs.first ?? nil,
                let work = workFDs.first ?? nil
            else { return nil }
            func identity(_ fd: Int32) -> FolderIdentity? {
                var info = stat()
                return fstat(fd, &info) == 0 ? FolderIdentity(info) : nil
            }
            guard let macID = identity(mac), let baseID = identity(base),
                let workID = identity(work)
            else { return nil }
            let roots = MacSyncRoots(
                mac: folder.mac, macIdentity: macID, baseline: folder.baseline.path,
                baselineIdentity: baseID, workspace: workspace.path, workspaceIdentity: workID)
            return (lastSent, roots)
        }
    }

    /// Looks at one path of the project folder again at the next pass, as an event would, so a
    /// path the person took is no longer listed once it is settled.
    public func recheck(projectPath relative: String) {
        guard let folder = folders.first else { return }
        note(eventPath: folder.mac + "/" + relative)
    }

    /// Feeds one event by hand, as FSEvents would (tests).
    func note(eventPath: String, flags: FSEventStreamEventFlags = 0) {
        queue.async { [self] in handle(eventPath: eventPath, flags: flags) }
    }

    /// Waits until the queue has done what was given to it before (tests).
    func waitIdle() { queue.sync {} }

    /// How many walks of every folder ran (tests).
    var walks: Int { queue.sync { walkCount } }

    // MARK: Events

    private func handle(eventPath: String, flags: FSEventStreamEventFlags) {
        guard !halted, let key = key(of: eventPath) else { return }
        let lost = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
        let isFolder = flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0
        let moves = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed)
        if flags & lost != 0 {
            pendingScans.insert(key)
        } else if key.path.isEmpty {
            return
        } else if isIgnored(key.path, isFolder: isFolder) {
            return
        } else if isFolder {
            // A folder that arrives, moves or goes can bring many files with one event.
            guard flags & moves != 0 else { return }
            pendingScans.insert(key)
        } else if pending.count >= maxTracked {
            // A burst larger than the tracked set: walk instead of keeping every path.
            pending = []
            rescanAll = true
        } else if syncing || !rescanAll {
            // A syncing watcher keeps the paths while a walk is owed (review S2).
            pending.insert(key)
        }
        if pendingScans.count > 64 {
            pendingScans = []
            rescanAll = true
        }
        requestTick()
    }

    /// The folder and the path below it, or nil for a path outside every folder or one that
    /// is not a clean relative path.
    func key(of eventPath: String) -> Key? {
        var best: Key?
        var bestLength = -1
        for (index, folder) in folders.enumerated() {
            for base in [realRoots[index], folder.mac] where base.count > bestLength {
                if eventPath == base {
                    best = Key(folder: index, path: "")
                    bestLength = base.count
                } else if eventPath.hasPrefix(base + "/") {
                    let relative = String(eventPath.dropFirst(base.count + 1))
                    guard (try? ShareFileReader.validatedParts(relative)) != nil else { continue }
                    best = Key(folder: index, path: relative)
                    bestLength = base.count
                }
            }
        }
        return best
    }

    /// True for a path never looked at: a `.git` part, a VM-local folder name, or a path the
    /// run's exclusions keep out.
    func isIgnored(_ relative: String, isFolder: Bool = false) -> Bool {
        for part in relative.utf8.split(separator: UInt8(ascii: "/")) {
            let name = String(decoding: part, as: UTF8.self).lowercased()
            if Self.buildOutputNames.contains(name) || vmLocal.contains(name) { return true }
        }
        return exclusions.reason(forPath: relative, isFolder: isFolder) != nil
    }

    private func requestTick() {
        guard !scheduled, !halted else { return }
        scheduled = true
        let now = timer.now()
        var due = now + settle
        if syncing {
            // A sync pass every `syncInterval`; the notice keeps its own interval (`deliver`).
            if let lastPassAt { due = max(due, lastPassAt + syncInterval) }
        } else if let lastSentAt {
            due = max(due, lastSentAt + interval)
        }
        timer.after(due - now) { [weak self] in
            guard let self else { return }
            self.queue.async { self.tick() }
        }
    }

    // MARK: Comparing

    private func tick() {
        scheduled = false
        guard !halted else { return }
        let now = timer.now()
        if overflow && (!pending.isEmpty || !pendingScans.isEmpty) { rescanAll = true }
        // A scan of a whole folder is a walk.
        if syncing, pendingScans.contains(where: { $0.path.isEmpty }) { rescanAll = true }
        // Review S2: a syncing watcher walks at most once per `interval`; meanwhile it looks at
        // the paths it was told of, one by one, and the walk stays owed.
        let walkNow = rescanAll && (!syncing || lastWalkAt.map { now >= $0 + interval } ?? true)
        if !walkNow {
            let scans = pendingScans.sorted()
            pendingScans = []
            for key in scans where syncing || !rescanAll {
                if key.path.isEmpty { pendingScans.insert(key) } else { scan(key) }
            }
            let items = pending.union(retry).sorted()
            pending = []
            retry = []
            for key in items where syncing || !rescanAll { evaluate(key) }
        }
        if walkNow {
            pending = []
            pendingScans = []
            retry = []
            rescanAll = false
            fullWalk()
            rescanAll = false
            lastWalkAt = now
        }
        guard !halted else { return }
        if syncing {
            lastPassAt = timer.now()
            deliver()
            // An owed walk or a path left for a retry needs another pass.
            if rescanAll || !retry.isEmpty || !pendingScans.isEmpty { requestTick() }
        } else {
            send()
        }
    }

    /// Compares one path of the event list.
    private func evaluate(_ key: Key) {
        guard let parts = try? ShareFileReader.validatedParts(key.path), let name = parts.last,
            key.folder < macFDs.count
        else { return }
        let macRoot = macFDs[key.folder]
        let baseRoot = baseFDs[key.folder]
        let macParent = MacCopyCompare.openFolder(root: macRoot, parts: parts.dropLast())
        let baseParent = MacCopyCompare.openFolder(root: baseRoot, parts: parts.dropLast())
        defer {
            if let macParent, macParent != macRoot { Darwin.close(macParent) }
            if let baseParent, baseParent != baseRoot { Darwin.close(baseParent) }
        }
        let mac = MacCopyCompare.entry(parent: macParent, name: name)
        let base = MacCopyCompare.entry(parent: baseParent, name: name)
        if mac == .folder || base == .folder {
            scan(key)
            return
        }
        if isIgnored(key.path) { return }
        var differs = MacCopyCompare.differs(
            macParent: macParent, baseParent: baseParent, name: name)
        if differs {
            differs = sync(key, parts: parts, macParent: macParent, baseParent: baseParent)
        }
        mark(key, differs: differs)
    }

    // MARK: Sync (next version plan, E4)

    /// Plans one differing file of a folder that syncs and brings it in. True when the path
    /// still differs and stays listed: a conflict, a skipped path or a failed write. A folder
    /// that does not sync keeps every path listed.
    private func sync(_ key: Key, parts: [String], macParent: Int32?, baseParent: Int32?) -> Bool {
        guard key.folder < writers.count, let writer = writers[key.folder], let name = parts.last
        else { return true }
        // Review S1: the ticket is taken before the sides are read, so a step planned on the
        // state of an apply, an Undo or a Finish half done is never carried out.
        var ticket: UInt64?
        if let gate {
            guard let open = gate.ticket(runId) else {
                keepForRetry(key)
                return true
            }
            ticket = open
        }
        let workRoot = workFDs[key.folder]
        let workParent = MacCopyCompare.openFolder(root: workRoot, parts: parts.dropLast())
        defer { if let workParent, workParent != workRoot { Darwin.close(workParent) } }
        let mac = MacCopyCompare.entry(parent: macParent, name: name)
        let base = MacCopyCompare.entry(parent: baseParent, name: name)
        var work = MacCopyCompare.entry(parent: workParent, name: name)
        // Only the time differs: the workspace still holds the baseline's content.
        if work != base, Self.sameFile(work, base, workParent, baseParent, name) { work = base }
        let sameMacWork: Bool
        if case .absent = mac, case .absent = work {
            sameMacWork = true
        } else {
            sameMacWork = Self.sameFile(mac, work, macParent, workParent, name)
        }
        let check = MacSyncPlan.Guard(
            active: !halted,
            isGit: parts.contains { $0.lowercased() == ".git" },
            isVMLocal: parts.contains { vmLocal.contains($0.lowercased()) },
            isExcluded: isIgnored(key.path),
            isSpecial: [macParent, baseParent, workParent].contains {
                Self.isSpecial(parent: $0, name: name)
            })
        let outcome: WriteOutcome
        switch MacSyncPlan.step(
            mac: mac, base: base, work: work, sameMacWork: sameMacWork, guard: check)
        {
        case .same:
            conflicts.remove(key)
            attempts[key] = nil
            return false
        case .bringIn:
            outcome = write(ticket) { try writer.bringIn(key.path) }
        case .adopt:
            outcome = write(ticket) { try writer.adopt(key.path) }
        case .conflict:
            outcome = .conflict
        case .skip:
            outcome = .skipped
        }
        switch outcome {
        case .written:
            synced = min(synced + 1, MacCopyChange.maxCount)
            conflicts.remove(key)
            attempts[key] = nil
            return false
        case .conflict:
            conflicts.insert(key)
            attempts[key] = nil
            return true
        case .held:
            keepForRetry(key)
            return true
        case .failed:
            conflicts.remove(key)
            // Review N3: a write that failed (the baseline's, say) is tried again soon.
            let count = (attempts[key] ?? 0) + 1
            if count <= Self.maxRetries {
                attempts[key] = count
                keepForRetry(key)
            } else {
                attempts[key] = nil
            }
            return true
        case .skipped:
            conflicts.remove(key)
            return true
        }
    }

    private enum WriteOutcome { case written, conflict, held, failed, skipped }

    /// Runs one write of the writer through the gate.
    private func write(_ ticket: UInt64?, _ body: () throws -> MacSyncWriteResult) -> WriteOutcome {
        func run() -> WriteOutcome {
            switch try? body() {
            case .written?: return .written
            case .conflict?: return .conflict
            case nil: return .failed
            }
        }
        guard let gate, let ticket else { return run() }
        return gate.write(runId, ticket: ticket, run) ?? .held
    }

    /// Keeps a path for the next pass, within the tracked bound; past it the next walk finds it.
    private func keepForRetry(_ key: Key) {
        if retry.count < maxTracked { retry.insert(key) } else { rescanAll = true }
    }

    /// True when both entries are regular files of the same size and content.
    private static func sameFile(
        _ left: MacCopyCompare.Entry, _ right: MacCopyCompare.Entry, _ leftParent: Int32?,
        _ rightParent: Int32?, _ name: String
    ) -> Bool {
        guard case .file(let size, _, _) = left, case .file(let other, _, _) = right, size == other,
            let leftParent, let rightParent
        else { return false }
        return MacCopyCompare.sameContent(leftParent, rightParent, name: name, size: size)
    }

    /// True for a pipe, a socket or a device, which `MacCopyCompare.entry` reports as absent.
    private static func isSpecial(parent: Int32?, name: String) -> Bool {
        guard let parent else { return false }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        let kind = info.st_mode & S_IFMT
        return kind != S_IFREG && kind != S_IFDIR && kind != S_IFLNK
    }

    private func mark(_ key: Key, differs: Bool) {
        guard differs else {
            changed.remove(key)
            return
        }
        guard !changed.contains(key) else { return }
        if changed.count >= maxTracked {
            rescanAll = true
            return
        }
        changed.insert(key)
    }

    /// Walks one folder, or all of a Mac folder for the path "", and compares what is there.
    private func scan(_ key: Key) {
        guard key.folder < macFDs.count else { return }
        let prefix = key.path
        changed = changed.filter {
            $0.folder != key.folder
                || !(prefix.isEmpty || $0.path == prefix || $0.path.hasPrefix(prefix + "/"))
        }
        var budget = walkLimit
        var counted = 0
        walkFolder(key.folder, prefix: prefix, budget: &budget, counted: &counted)
        if budget <= 0 { walkCut = true }
    }

    /// Walks every folder from its root; keeps the first `maxTracked` differing paths and
    /// counts all of them.
    private func fullWalk() {
        walkCount += 1
        changed = []
        var budget = walkLimit
        var counted = 0
        for index in folders.indices {
            walkFolder(index, prefix: "", budget: &budget, counted: &counted)
        }
        total = counted
        overflow = counted > changed.count || budget <= 0
        walkCut = budget <= 0
    }

    private func walkFolder(_ index: Int, prefix: String, budget: inout Int, counted: inout Int) {
        let parts: [String]
        if prefix.isEmpty {
            parts = []
        } else {
            guard let checked = try? ShareFileReader.validatedParts(prefix),
                !isIgnored(prefix, isFolder: true)
            else { return }
            parts = checked
        }
        let macRoot = macFDs[index]
        let baseRoot = baseFDs[index]
        let mac = MacCopyCompare.openFolder(root: macRoot, parts: parts[...])
        let base = MacCopyCompare.openFolder(root: baseRoot, parts: parts[...])
        defer {
            if let mac, mac != macRoot { Darwin.close(mac) }
            if let base, base != baseRoot { Darwin.close(base) }
        }
        walk(
            index, relative: prefix, mac: mac, base: base, depth: 0, budget: &budget,
            counted: &counted)
    }

    private func walk(
        _ index: Int, relative: String, mac: Int32?, base: Int32?, depth: Int,
        budget: inout Int, counted: inout Int
    ) {
        guard depth <= Self.maxDepth, budget > 0, !halted else { return }
        var names = Set<String>()
        for fd in [mac, base].compactMap({ $0 }) {
            names.formUnion(MacCopyCompare.names(in: fd, limit: max(budget, 1)))
        }
        for name in names.sorted() {
            guard budget > 0, !halted else { return }
            budget -= 1
            let path = relative.isEmpty ? name : relative + "/" + name
            let macEntry = MacCopyCompare.entry(parent: mac, name: name)
            let baseEntry = MacCopyCompare.entry(parent: base, name: name)
            if macEntry == .folder || baseEntry == .folder {
                if isIgnored(path, isFolder: true) { continue }
                // A file or link on one side and a folder on the other: the file differs.
                if macEntry != .folder && macEntry != .absent
                    || baseEntry != .folder && baseEntry != .absent
                {
                    record(Key(folder: index, path: path), counted: &counted)
                }
                let macFD = macEntry == .folder ? Self.child(of: mac, name) : nil
                let baseFD = baseEntry == .folder ? Self.child(of: base, name) : nil
                defer {
                    if let macFD { Darwin.close(macFD) }
                    if let baseFD { Darwin.close(baseFD) }
                }
                walk(
                    index, relative: path, mac: macFD, base: baseFD, depth: depth + 1,
                    budget: &budget, counted: &counted)
                continue
            }
            if isIgnored(path) { continue }
            if MacCopyCompare.differs(macParent: mac, baseParent: base, name: name) {
                let key = Key(folder: index, path: path)
                guard let parts = try? ShareFileReader.validatedParts(path),
                    sync(key, parts: parts, macParent: mac, baseParent: base)
                else { continue }
                record(key, counted: &counted)
            }
        }
    }

    /// The folder `name` in `parent`, opened without following a link.
    private static func child(of parent: Int32?, _ name: String) -> Int32? {
        guard let parent else { return nil }
        let fd = openat(parent, name, MacCopyCompare.folderFlags)
        return fd >= 0 ? fd : nil
    }

    private func record(_ key: Key, counted: inout Int) {
        counted += 1
        if changed.count < maxTracked {
            changed.insert(key)
        } else if !changed.contains(key) {
            // Past the tracked set: count the rest with a walk of every folder.
            overflow = true
            rescanAll = true
        }
    }

    // MARK: Notice

    /// The notice for what differs now. A path that `MacCopyChange` would refuse (a control or
    /// format character, too long) is left out of the list but still counted.
    func notice() -> MacCopyChange {
        var paths: [MacCopyChange.Path] = []
        for key in changed.sorted() {
            guard paths.count < MacCopyChange.maxPaths else { break }
            let path = MacCopyChange.Path(folder: folders[key.folder].mac, path: key.path)
            if path.isValid { paths.append(path) }
        }
        let count = overflow ? max(total, changed.count) : changed.count
        var listed: [String] = []
        for key in changed.sorted() where conflicts.contains(key) {
            guard listed.count < MacCopyChange.maxConflicts else { break }
            let path = folders[key.folder].mac + "/" + key.path
            if MacCopyChange.isValidConflict(path) { listed.append(path) }
        }
        return MacCopyChange(
            runId: runId.rawValue, count: min(max(count, paths.count), MacCopyChange.maxCount),
            paths: paths, synced: synced, conflicts: listed, incomplete: walkCut)
    }

    /// Sends the notice of a sync pass, at most once per `interval`: the first at once, a later
    /// one when the interval is up (a trailing send with the newest state).
    private func deliver() {
        let now = timer.now()
        guard let lastSentAt, now < lastSentAt + interval else {
            send()
            return
        }
        guard !sendScheduled, notice() != lastSent else { return }
        sendScheduled = true
        timer.after(lastSentAt + interval - now) { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.sendScheduled = false
                guard !self.halted else { return }
                self.deliver()
            }
        }
    }

    private func send() {
        let notice = notice()
        guard notice != lastSent, notice.violation == nil else { return }
        lastSent = notice
        lastSentAt = timer.now()
        sink(notice)
    }
}
