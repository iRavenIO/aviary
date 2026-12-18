import AviaryKit
import CoreServices
import Darwin
import Foundation

/// What happened to one path, as far as the live record cares.
struct DirectEventKinds: OptionSet, Sendable {
    let rawValue: UInt8
    static let created = DirectEventKinds(rawValue: 1)
    static let removed = DirectEventKinds(rawValue: 2)
    static let renamed = DirectEventKinds(rawValue: 4)
    static let modified = DirectEventKinds(rawValue: 8)
    /// The system says events were lost: the list may be incomplete.
    static let lost = DirectEventKinds(rawValue: 16)
}

/// One file-level event: an absolute path and what happened to it.
struct DirectFileEvent: Sendable, Equatable {
    var path: String
    var kinds: DirectEventKinds
}

/// Where the live record gets its events. The real one is an FSEvents stream; tests feed fake
/// events through `deliver`.
protocol DirectEventSource: Sendable {
    /// Starts watching `roots`. False when the watch could not start.
    func start(roots: [String], deliver: @escaping @Sendable ([DirectFileEvent]) -> Void) -> Bool
    /// Flushes the events still waiting, delivers them and stops. Safe to call twice.
    func stop()
}

/// One FSEvents stream over all roots: file-level events, no history, started now.
final class FSEventsDirectSource: DirectEventSource, @unchecked Sendable {
    private let queue = DispatchQueue(label: "aviary.direct-live-record")
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    fileprivate var deliver: (@Sendable ([DirectFileEvent]) -> Void)?

    func start(roots: [String], deliver: @escaping @Sendable ([DirectFileEvent]) -> Void) -> Bool {
        lock.withLock {
            guard stream == nil, !roots.isEmpty else { return false }
            self.deliver = deliver
            let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
                guard let info else { return }
                let source = Unmanaged<FSEventsDirectSource>.fromOpaque(info).takeUnretainedValue()
                let list = unsafeBitCast(paths, to: CFArray.self) as? [String] ?? []
                var events: [DirectFileEvent] = []
                for index in 0..<min(count, list.count) {
                    let kinds = FSEventsDirectSource.kinds(of: flags[index])
                    if !kinds.isEmpty {
                        events.append(DirectFileEvent(path: list[index], kinds: kinds))
                    }
                }
                if !events.isEmpty { source.deliver?(events) }
            }
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passRetained(self).toOpaque(), retain: nil,
                release: { info in
                    if let info { Unmanaged<FSEventsDirectSource>.fromOpaque(info).release() }
                }, copyDescription: nil)
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot)
            guard
                let made = FSEventStreamCreate(
                    nil, callback, &context, roots as CFArray,
                    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, flags)
            else {
                Unmanaged<FSEventsDirectSource>.fromOpaque(context.info!).release()
                return false
            }
            FSEventStreamSetDispatchQueue(made, queue)
            guard FSEventStreamStart(made) else {
                FSEventStreamInvalidate(made)
                FSEventStreamRelease(made)
                return false
            }
            stream = made
            return true
        }
    }

    func stop() {
        let made = lock.withLock { () -> FSEventStreamRef? in
            let current = stream
            stream = nil
            return current
        }
        guard let made else { return }
        // Not on the stream's queue, so the flush can deliver what is waiting.
        FSEventStreamFlushSync(made)
        queue.sync {
            FSEventStreamStop(made)
            FSEventStreamInvalidate(made)
            FSEventStreamRelease(made)
        }
        deliver = nil
    }

    static func kinds(of flags: FSEventStreamEventFlags) -> DirectEventKinds {
        func has(_ flag: Int) -> Bool { flags & FSEventStreamEventFlags(flag) != 0 }
        var kinds: DirectEventKinds = []
        if has(kFSEventStreamEventFlagItemCreated) { kinds.insert(.created) }
        if has(kFSEventStreamEventFlagItemRemoved) { kinds.insert(.removed) }
        if has(kFSEventStreamEventFlagItemRenamed) { kinds.insert(.renamed) }
        if has(kFSEventStreamEventFlagItemModified) || has(kFSEventStreamEventFlagItemInodeMetaMod)
            || has(kFSEventStreamEventFlagItemChangeOwner)
            || has(kFSEventStreamEventFlagItemXattrMod)
            || has(kFSEventStreamEventFlagItemFinderInfoMod)
        {
            kinds.insert(.modified)
        }
        if has(kFSEventStreamEventFlagMustScanSubDirs) || has(kFSEventStreamEventFlagUserDropped)
            || has(kFSEventStreamEventFlagKernelDropped)
            || has(kFSEventStreamEventFlagEventIdsWrapped)
        {
            kinds.insert(.lost)
        }
        return kinds
    }
}

/// What the live record holds when the run ends.
struct DirectLiveSnapshot: Sendable, Equatable {
    var roots: [String]
    var paths: [String: DirectEventKinds]
    /// Events for paths that arrived after the cap was reached.
    var overflowEvents: Int
    var truncated: Bool
    var lost: Bool
    var started: Bool
}

/// The change record of a run with several Direct roots (desktop SSH plan, section 9.3). It
/// keeps the set of changed paths, never their content: there is no start snapshot, so the
/// list built from it is a report and no undo. The set is bounded: past `maxPaths` it only
/// counts, and marks itself truncated.
final class DirectLiveRecord: @unchecked Sendable {
    static let maxPaths = 200_000

    /// The real path of `path` (links resolved, `/private` kept), or `path` when it has none.
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private let roots: [String]
    private let source: any DirectEventSource
    private let cap: Int
    private let lock = NSLock()
    private var paths: [String: DirectEventKinds] = [:]
    private var overflow = 0
    private var truncated = false
    private var lost = false
    private var started = false
    private var stopped = false

    init(roots: [String], source: any DirectEventSource, cap: Int = DirectLiveRecord.maxPaths) {
        self.roots = roots
        self.source = source
        self.cap = cap
    }

    /// Starts the stream. False when it could not start; the list then says so.
    func start() -> Bool {
        let ok = source.start(roots: roots) { [self] events in record(events) }
        lock.withLock { started = ok }
        return ok
    }

    func record(_ events: [DirectFileEvent]) {
        lock.withLock {
            guard !stopped else { return }
            for event in events {
                if event.kinds.contains(.lost) { lost = true }
                let kinds = event.kinds.subtracting(.lost)
                if kinds.isEmpty { continue }
                if let old = paths[event.path] {
                    paths[event.path] = old.union(kinds)
                } else if paths.count < cap {
                    paths[event.path] = kinds
                } else {
                    truncated = true
                    overflow += 1
                }
            }
        }
    }

    /// The paths held so far, for a test that waits for the stream.
    func peek() -> [String: DirectEventKinds] { lock.withLock { paths } }

    /// Stops the stream (the events still waiting are delivered first) and returns the record.
    /// Safe to call twice.
    func finish() -> DirectLiveSnapshot {
        source.stop()
        return lock.withLock {
            stopped = true
            return DirectLiveSnapshot(
                roots: roots, paths: paths, overflowEvents: overflow, truncated: truncated,
                lost: lost, started: started)
        }
    }
}

/// The records of the runs that have one, by run.
final class DirectLiveRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [RunID: DirectLiveRecord] = [:]
    let makeSource: @Sendable () -> any DirectEventSource

    init(makeSource: @escaping @Sendable () -> any DirectEventSource = { FSEventsDirectSource() }) {
        self.makeSource = makeSource
    }

    func add(_ record: DirectLiveRecord, run: RunID) {
        lock.withLock { records[run] = record }
    }

    func take(run: RunID) -> DirectLiveRecord? {
        lock.withLock { records.removeValue(forKey: run) }
    }
}

/// The run-end list of a run with several roots: a report, never a restore.
struct DirectLiveList: Sendable, Equatable {
    /// The most entries the list names; the rest are counted.
    static let maxListed = 2000
    static let noUndoNote = "No undo for this run: it has no start snapshot."

    struct RootCount: Sendable, Equatable {
        var root: String
        /// Changes not named in `changes`.
        var other: Int
    }

    /// Protected, runnable (flagged) and dot-file paths, as absolute paths.
    var changes: [DirectChange]
    var roots: [RootCount]
    var truncated: Bool
    var lost: Bool
    var started: Bool
    var overflowEvents: Int

    var flagged: [String] { changes.filter(\.flagged).map(\.path) }
    var total: Int { changes.count + roots.reduce(0) { $0 + $1.other } }

    /// `none` only when the record was whole and empty.
    var status: RunChangeStatus {
        started && !truncated && !lost && total == 0 ? .none : .direct
    }

    var warnings: [String] {
        var out: [String] = []
        if !started {
            out.append("The changes could not be recorded: the folders were not watched.")
        }
        if truncated {
            out.append(
                "More than \(DirectLiveRecord.maxPaths) paths changed: the list is cut and counts at least \(DirectLiveRecord.maxPaths + overflowEvents) changes."
            )
        }
        if lost { out.append("The system dropped some change events: the list may be incomplete.") }
        return out
    }

    var json: RecordJSON {
        var members: [String: RecordJSON] = [
            "snapshot": .bool(false), "noUndo": .bool(true), "count": .int(Int64(total)),
            "truncated": .bool(truncated),
            "changes": .array(
                changes.map {
                    .object([
                        "kind": .string($0.kind), "path": .string($0.path),
                        "flagged": .bool($0.flagged),
                    ])
                }),
            "roots": .array(
                roots.map { .object(["path": .string($0.root), "other": .int(Int64($0.other))]) }),
        ]
        members["note"] = .string(([Self.noUndoNote] + warnings).joined(separator: " "))
        return .object(members)
    }

    var notes: [String] {
        var out: [String] = []
        let noun = total == 1 ? "file" : "files"
        out.append("Shared folders: \(total) \(noun) changed (no undo for this run).")
        let risky = flagged
        if !risky.isEmpty {
            let shown = risky.prefix(5).joined(separator: ", ")
            let more = risky.count > 5 ? ", and \(risky.count - 5) more" : ""
            out.append("Can run on your Mac: \(shown)\(more).")
        }
        out.append(contentsOf: warnings)
        return out
    }

    // MARK: Building the list

    /// Builds the list from a record. Reads each path with `lstat` (no content, no link
    /// followed) for the executable bit and to tell a removed path from a changed one.
    static func make(
        from snapshot: DirectLiveSnapshot, protected: ProtectedPaths
    ) -> DirectLiveList {
        let roots = snapshot.roots.map {
            $0.hasSuffix("/") && $0.count > 1 ? String($0.dropLast()) : $0
        }
        let folded = roots.map { $0.lowercased() }
        var flaggedEntries: [DirectChange] = []
        var dotEntries: [DirectChange] = []
        var other = [Int](repeating: 0, count: roots.count)
        for (path, kinds) in snapshot.paths {
            guard let index = folded.indices.first(where: { within(path.lowercased(), folded[$0]) })
            else { continue }
            let relative = String(path.dropFirst(roots[index].count)).trimmingCharacters(
                in: CharacterSet(charactersIn: "/"))
            if relative.isEmpty { continue }
            var info = stat()
            let exists = lstat(path, &info) == 0
            // A path made and removed again in the run left nothing behind.
            if !exists, kinds.contains(.created), !kinds.contains(.renamed) { continue }
            let kind: String
            if kinds.contains(.renamed) {
                kind = "renamed"
            } else if !exists {
                kind = "deleted"
            } else if kinds.contains(.created) {
                kind = "added"
            } else {
                kind = "modified"
            }
            let parts = relative.split(separator: "/").map { String($0).lowercased() }
            let runnable = canRunOnMac(parts: parts, info: exists ? info : nil)
            if protected.matches(relative) || runnable {
                flaggedEntries.append(DirectChange(kind: kind, path: path, flagged: true))
            } else if parts.contains(where: { $0.hasPrefix(".") }) {
                dotEntries.append(DirectChange(kind: kind, path: path, flagged: false))
            } else {
                other[index] += 1
            }
        }
        flaggedEntries.sort { $0.path < $1.path }
        dotEntries.sort { $0.path < $1.path }
        var listed = flaggedEntries + dotEntries
        if listed.count > maxListed {
            for entry in listed[maxListed...] {
                if let index = folded.indices.first(where: {
                    within(entry.path.lowercased(), folded[$0])
                }) {
                    other[index] += 1
                }
            }
            listed = Array(listed[..<maxListed])
        }
        return DirectLiveList(
            changes: listed,
            roots: roots.indices.map { RootCount(root: roots[$0], other: other[$0]) },
            truncated: snapshot.truncated, lost: snapshot.lost, started: snapshot.started,
            overflowEvents: snapshot.overflowEvents)
    }

    private static func within(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    /// Files that can run on the Mac: the executable bit on a regular file, `.command`, any
    /// part of a `.app` bundle, and anything under `.git/hooks` or `.husky`. `parts` are the
    /// lower-cased names below the root.
    static func canRunOnMac(parts: [String], info: stat?) -> Bool {
        if let info, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0 { return true }
        if let last = parts.last, last.hasSuffix(".command") { return true }
        if parts.contains(where: { $0.hasSuffix(".app") }) { return true }
        if parts.contains(".husky") { return true }
        for index in parts.indices.dropLast()
        where parts[index] == ".git" && parts[index + 1] == "hooks" {
            return true
        }
        return false
    }
}
