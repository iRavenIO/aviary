import AviaryKit
import CryptoKit
import Darwin
import Foundation

/// What a save did besides taking the run's files: for the notes of the run. Counts only, because
/// the names are a guest's.
public struct AgentStateJoinReport: Sendable, Equatable {
    /// Memory files that this run and another had changed, joined by lines.
    public var joined = 0
    /// Memory files whose other form went into a file beside them: too large to join, or no time
    /// was left for it.
    public var beside = 0
    /// Other files that this run and another had changed, of which the later form stayed.
    public var replaced = 0
    /// Files other than memory left out because the state would have passed its limits.
    public var leftOut = 0
    /// Texts of memory left out for the same reason. What was stored before is never one of them.
    public var memoryLeftOut = 0
    /// Files of the run left out because another run had changed the same ones and there was no
    /// place to set the stored texts beside them. The stored ones stayed.
    public var runLeftOut = 0
    /// Files missing in the run's state that stayed, because the guest had left files out.
    public var missingKept = 0
    /// Why the stored state could not be read and was set aside, or nil.
    public var damaged: String?

    public var notes: [String] {
        func files(_ count: Int, _ kind: String) -> String {
            count == 1 ? "1 \(kind)file" : "\(count) \(kind)files"
        }
        var out: [String] = []
        if let damaged {
            out.append(
                "The stored agent state could not be read (\(damaged)), so this run's state took "
                    + "its place. The file was kept as state.bad.")
        }
        if joined > 0 {
            out.append(
                "Another run had changed \(files(joined, "memory ")) too, so both texts were joined."
            )
        }
        if beside > 0 {
            out.append(
                "Another run had changed \(files(beside, "memory ")) too, which was not joined. "
                    + "The other text is in a file beside, named \"other\".")
        }
        if replaced > 0 {
            out.append(
                "Another run had changed \(files(replaced, "")) of the agent's state too. The "
                    + "later form was kept.")
        }
        if leftOut > 0 {
            out.append(
                "\(files(leftOut, "")) of the agent's state, the oldest conversations first, "
                    + (leftOut == 1 ? "was" : "were")
                    + " left out because the state had reached its limit.")
        }
        if memoryLeftOut > 0 {
            out.append(
                "This run's text of \(files(memoryLeftOut, "memory ")) was not stored, because the "
                    + "memory of the project has reached the limit of the state. What was stored "
                    + "before is still there.")
        }
        if runLeftOut > 0 {
            out.append(
                "\(files(runLeftOut, "")) of this run "
                    + (runLeftOut == 1 ? "was" : "were")
                    + " not stored: another run had changed the same files, and there was no place "
                    + "for both forms. What was stored before is still there.")
        }
        if missingKept > 0 {
            out.append(
                "\(files(missingKept, "")) of the stored state "
                    + (missingKept == 1 ? "was" : "were")
                    + " missing in this run and stayed: files were left out of this save, so a "
                    + "missing one does not count as deleted.")
        }
        return out
    }
}

/// Decides what the stored state becomes when a run saves. It
/// reads the two states by descriptor and writes nothing.
struct AgentStateJoin {
    /// The most files one save sets beside. A guest chooses the files, and the save holds the
    /// lock of the project's state. Past it the stored text stays, and the note counts the run's.
    static let mostBeside = 100
    /// A joined state above the first part of a limit is cut to the second one. The guest refuses a
    /// whole save past a limit, so a state filled to the brim would let the next run store nothing.
    static let fullPercent = 90
    static let roomPercent = 75
    /// The most bytes read back from the end of one file in search of a time.
    static let maxTimeBytes = 4 << 20

    enum Source {
        case now(AgentStateStoredFile)
        case run(AgentStateStoredFile)
        case text(Data)
    }

    struct Item {
        var path: String
        var mode: UInt32
        var source: Source
        /// The run whose text it is, when that is known.
        var from: String?

        var size: UInt64 {
            switch source {
            case .now(let file), .run(let file): file.size
            case .text(let data): UInt64(data.count)
            }
        }
    }

    let base: AgentStateBase
    let now: [AgentStateStoredFile]
    let run: [AgentStateStoredFile]
    let nowFD: Int32
    let runFD: Int32
    let memoryPaths: [String]
    let entries: [[UInt8]]
    let limits: AgentStateLimits
    let runID: String?
    /// Which run a text of the stored state came from (`AgentStateSavers`).
    let savers: AgentStateSavers
    /// When the stored state was saved, and when this one is: the time of a file that holds none.
    let nowSavedAt: Date
    let runSavedAt: Date
    /// The files the guest left out of the run's state. Above 0 a missing file is not a deleted one.
    let skipped: Int
    /// Past it files are taken whole, without comparing or reading them.
    let deadline: ContinuousClock.Instant

    private(set) var report = AgentStateJoinReport()
    private var items: [[UInt8]: Item] = [:]
    private var order: [[UInt8]] = []
    private var lines: AgentStateLineJoin
    /// Texts of now that go into a file beside the path.
    private var aside: [(path: String, file: AgentStateStoredFile)] = []

    init(
        base: AgentStateBase, now: [AgentStateStoredFile], run: [AgentStateStoredFile],
        nowFD: Int32, runFD: Int32, memoryPaths: [String], entries: [[UInt8]],
        limits: AgentStateLimits, runID: String?, savers: AgentStateSavers, nowSavedAt: Date,
        runSavedAt: Date, skipped: Int, deadline: ContinuousClock.Instant
    ) {
        self.base = base
        self.now = now
        self.run = run
        self.nowFD = nowFD
        self.runFD = runFD
        self.memoryPaths = memoryPaths
        self.entries = entries
        self.limits = limits
        self.runID = runID
        self.savers = savers
        self.nowSavedAt = nowSavedAt
        self.runSavedAt = runSavedAt
        self.skipped = skipped
        self.deadline = deadline
        lines = AgentStateLineJoin(deadline: deadline)
    }

    private var isLate: Bool { ContinuousClock.now >= deadline }

    /// True when nobody changed the stored state since the run began: then the run's files are the
    /// new state as they are.
    var nobodyElseSaved: Bool {
        now.count == base.files.count
            && now.allSatisfy {
                let known = base.files[$0.key]
                return known?.hash == $0.hash && known?.mode == $0.mode
            }
    }

    mutating func joined() throws -> [Item] {
        let nowFiles = Dictionary(now.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let runFiles = Dictionary(run.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        for file in run {
            let known = base.files[file.key]
            let stored = nowFiles[file.key]
            if let known, known.hash == file.hash {
                // Unchanged by the run: as it is now, also when another run removed it.
                guard let stored else { continue }
                put(stored, mode: file.mode != known.mode ? file.mode : stored.mode)
            } else if let stored, stored.hash != file.hash, stored.hash != known?.hash {
                try joinBoth(known: known, stored: stored, file: file)
            } else {
                // Changed by the run alone, new, or changed by both in the same way.
                put(own: file)
            }
        }
        for file in now where runFiles[file.key] == nil {
            // Removed by the run, and by nobody changed since.
            if let known = base.files[file.key], known.hash == file.hash {
                if skipped == 0 { continue }
                report.missingKept += 1
            }
            put(file, mode: file.mode)
        }
        settlePlaces(runFiles: runFiles)
        for (path, file) in aside { putBeside(path, file) }
        keepLimits(nowFiles)
        return order.compactMap { items[$0] }
    }

    private func isMemory(_ path: String) -> Bool {
        AgentStateMemoryReader.isMemory(path, memoryPaths: memoryPaths)
    }

    private mutating func put(_ key: [UInt8], _ item: Item) {
        if items.updateValue(item, forKey: key) == nil { order.append(key) }
    }

    private mutating func put(_ stored: AgentStateStoredFile, mode: UInt32) {
        put(
            stored.key,
            Item(
                path: stored.path, mode: mode, source: .now(stored),
                from: savers.run(of: stored.key, hash: stored.hash)))
    }

    private mutating func put(own file: AgentStateStoredFile) {
        put(file.key, Item(path: file.path, mode: file.mode, source: .run(file), from: runID))
    }

    /// The run and another run both changed the file, each in its own way.
    private mutating func joinBoth(
        known: AgentStateBase.File?, stored: AgentStateStoredFile, file: AgentStateStoredFile
    ) throws {
        guard isMemory(file.path) else {
            report.replaced += 1
            // No record holds the time of a change, but each line of a conversation does. A file
            // without one counts as changed when its state was saved.
            if lastChange(.now(stored)) > lastChange(.run(file)) {
                put(stored, mode: stored.mode)
            } else {
                put(own: file)
            }
            return
        }
        let most = UInt64(AgentStateBase.maxTextBytes)
        if stored.size <= most, file.size <= most, !isLate {
            let text = try joinedText(known: known, stored: stored, file: file)
            if text.count <= AgentStateBase.maxTextBytes {
                report.joined += 1
                put(
                    file.key,
                    Item(path: file.path, mode: file.mode, source: .text(text), from: runID))
                return
            }
        }
        guard aside.count < Self.mostBeside else {
            report.runLeftOut += 1
            return put(stored, mode: stored.mode)
        }
        put(own: file)
        aside.append((file.path, stored))
    }

    private mutating func joinedText(
        known: AgentStateBase.File?, stored: AgentStateStoredFile, file: AgentStateStoredFile
    ) throws -> Data {
        let theirs = savers.run(of: stored.key, hash: stored.hash)
        return lines.join(
            base: known?.text ?? Data(), now: try stored.read(from: nowFD),
            run: try file.read(from: runFD), nowLabel: Self.label(theirs),
            runLabel: Self.label(runID ?? "that ended last"))
    }

    /// The line over a text of one run where two runs changed the same lines.
    static func label(_ run: String?) -> String {
        "<!-- Aviary: from " + (run.map { "run " + $0 } ?? "another run") + " -->"
    }

    /// The time in the last line that holds one, read from the end in growing parts, because one
    /// line can be longer than any fixed part. Without one it is the time its state was saved. A
    /// guest writes these lines: none is later than the save of its own state.
    private func lastChange(_ source: Source) -> Date {
        let (file, fd, saved): (AgentStateStoredFile, Int32, Date)
        switch source {
        case .now(let stored): (file, fd, saved) = (stored, nowFD, nowSavedAt)
        case .run(let own): (file, fd, saved) = (own, runFD, runSavedAt)
        case .text: return runSavedAt
        }
        let deadline = deadline
        var count = AgentSessionFinder.tailBytes
        while !isLate, let tail = try? file.tail(count, from: fd) {
            let time = AgentSessionFinder.lastTime(tail) { ContinuousClock.now >= deadline }
            if let time { return min(time, saved) }
            guard UInt64(count) < file.size, count < Self.maxTimeBytes else { break }
            count = min(count * 8, Self.maxTimeBytes)
        }
        return saved
    }

    // MARK: A file where the other state has a folder

    /// A state with a file at `a` and one at `a/b` can never be restored. The run's file keeps its
    /// place; of the other state a memory file moves beside, another kind is left out. With no place
    /// left beside, the stored memory file keeps its place.
    private mutating func settlePlaces(runFiles: [[UInt8]: AgentStateStoredFile]) {
        // Sorted with "/" before every other byte, all that is below a file comes right after it.
        let sorted = items.keys.sorted {
            $0.lexicographicallyPrecedes($1) { Self.rank($0) < Self.rank($1) }
        }
        var above: [UInt8]?
        for key in sorted {
            guard let upper = above, PersistEntry.isAtOrBelow(key, upper) else {
                above = key
                continue
            }
            // Within one state the two never meet, so just one of them is the run's.
            var loser = runFiles[upper] == nil ? upper : key
            if aside.count >= Self.mostBeside, case .now(let file)? = items[loser]?.source,
                isMemory(file.path)
            {
                loser = loser == upper ? key : upper
                report.runLeftOut += 1
                items[loser] = nil
                if loser == upper { above = key }
                continue
            }
            if loser == upper { above = key }
            guard case .now(let file)? = items.removeValue(forKey: loser)?.source else { continue }
            if isMemory(file.path) {
                aside.append((String(decoding: upper, as: UTF8.self), file))
            } else {
                report.replaced += 1
            }
        }
    }

    private static func rank(_ byte: UInt8) -> Int { byte == UInt8(ascii: "/") ? -1 : Int(byte) }

    /// Puts the text of `file` into a free name in the folder of `path`. The name holds a part of
    /// the text's hash, so the same text beside the same file stands once.
    private mutating func putBeside(_ path: String, _ file: AgentStateStoredFile) {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let folder = parts.dropLast().map { $0 + "/" }.joined()
        var stem = String(parts.last ?? "")
        if stem.hasSuffix(".md") { stem.removeLast(3) }
        // A file system takes 255 bytes of a name.
        while stem.utf8.count > 150 { stem.removeLast() }
        let hash = file.hash.map { String(format: "%02x", $0) }.joined()
        for length in [8, 64] {
            let name = folder + stem + ".other-" + hash.prefix(length) + ".md"
            let key = Array(name.utf8)
            if let there = items[key] {
                if Self.hash(of: there) == file.hash { return beside(1) }
                continue
            }
            guard AgentStatePath.problem(key, maxBytes: limits.maxPathBytes) == nil,
                entries.contains(where: { PersistEntry.isAtOrBelow(key, $0) }),
                !items.keys.contains(where: { PersistEntry.isAtOrBelow($0, key) }),
                !key.indices.contains(where: {
                    key[$0] == UInt8(ascii: "/") && items[Array(key[..<$0])] != nil
                })
            else { continue }
            put(
                key,
                Item(
                    path: name, mode: file.mode, source: .now(file),
                    from: savers.run(of: file.key, hash: file.hash)))
            return beside(1)
        }
        // No name is free or allowed, as beside a memory file that is an entry by itself: the stored
        // text keeps its place, and what the run has there is left out.
        let there = items.keys.filter {
            PersistEntry.isAtOrBelow($0, file.key) || PersistEntry.isAtOrBelow(file.key, $0)
        }
        for key in there { items[key] = nil }
        // Out of the order too: a path put back would else be in the state twice, and refused.
        order.removeAll { there.contains($0) }
        report.runLeftOut += there.count
        put(file, mode: file.mode)
    }

    private mutating func beside(_ count: Int) { report.beside += count }

    private static func hash(of item: Item) -> Data? {
        switch item.source {
        case .now(let file), .run(let file): file.hash
        case .text: nil
        }
    }

    // MARK: The limits

    /// Nothing to do up to `fullPercent` of the limits. Past it the state is made again: the memory
    /// stored before stays, then come the run's memory, the other files and the newest
    /// conversations, each while `roomPercent` of the limits holds it. Never fails: a run beside
    /// this one must not be able to cost it everything.
    private mutating func keepLimits(_ nowFiles: [[UInt8]: AgentStateStoredFile]) {
        func part(_ percent: Int) -> (files: Int, bytes: UInt64) {
            let bytes = limits.maxTotalBytes
            return (
                limits.maxFiles * percent / 100,
                bytes / 100 * UInt64(percent) + bytes % 100 * UInt64(percent) / 100
            )
        }
        let (full, room) = (part(Self.fullPercent), part(Self.roomPercent))
        guard items.count > full.files || size(of: items.values) > full.bytes else { return }
        var count = 0
        var total = UInt64(0)
        func fits(_ size: UInt64) -> Bool {
            count + 1 <= room.files && total + size <= room.bytes
        }
        let memory = order.filter { items[$0].map { isMemory($0.path) } ?? false }
        // A stored text whose own place went to a folder or file of the run is nowhere else.
        func isOnlyCopy(_ key: [UInt8]) -> Bool {
            if case .now(let file)? = items[key]?.source { return items[file.key] == nil }
            return false
        }
        for stored in memory.compactMap({ nowFiles[$0] }) {
            count += 1
            total += stored.size
        }
        for key in memory where isOnlyCopy(key) {
            count += 1
            total += items[key]?.size ?? 0
        }
        // A stored text that moved beside comes first: while it has no place, it stays where it was.
        var stays: Set<[UInt8]> = []
        func isMoved(_ key: [UInt8]) -> Bool {
            if case .now? = items[key]?.source { return nowFiles[key] == nil }
            return false
        }
        for key in memory.filter(isMoved) + memory.filter({ !isMoved($0) }) {
            guard let item = items[key], !isOnlyCopy(key) else { continue }
            guard let stored = nowFiles[key] else {
                if fits(item.size) {
                    count += 1
                    total += item.size
                } else {
                    items[key] = nil
                    report.memoryLeftOut += 1
                    if case .now(let file) = item.source {
                        report.beside -= 1
                        stays.insert(file.key)
                    }
                }
                continue
            }
            let others = total - stored.size
            if !stays.contains(key),
                item.size <= stored.size || others + item.size <= room.bytes
            {
                total = others + item.size
            } else {
                items[key] = Item(
                    path: stored.path, mode: stored.mode, source: .now(stored),
                    from: savers.run(of: stored.key, hash: stored.hash))
                // Of a pair that stays together only the text beside was counted.
                if !stays.contains(key) { report.memoryLeftOut += 1 }
            }
        }
        var others: [(key: [UInt8], isConversation: Bool, time: Date)] = []
        for key in order {
            guard let item = items[key], !isMemory(item.path) else { continue }
            let isConversation = item.path.hasSuffix(".jsonl")
            others.append(
                (key, isConversation, isConversation ? lastChange(item.source) : .distantPast))
        }
        others.sort {
            $0.isConversation != $1.isConversation ? !$0.isConversation : $0.time > $1.time
        }
        for other in others {
            guard let size = items[other.key]?.size else { continue }
            if fits(size) {
                count += 1
                total += size
            } else {
                items[other.key] = nil
                report.leftOut += 1
            }
        }
    }

    private func size(of items: some Sequence<Item>) -> UInt64 {
        items.reduce(UInt64(0)) { $0 + $1.size }
    }
}

/// Which run each memory text of a stored state came from. It is an extended attribute of
/// `state.bin`: it comes and goes with the file in one step, and an older Aviary, which knows only
/// format 1, still reads the state. When it is missing the join says "another run".
struct AgentStateSavers {
    private static let name = "com.iraven.aviary.saved-by"
    /// The most texts it names, so that it stays small.
    private static let most = 500
    private static let maxBytes = 64 << 10

    private var runs: [String: String] = [:]

    init() {}

    init(fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: Self.maxBytes)
        let count = fgetxattr(fd, Self.name, &bytes, bytes.count, 0, 0)
        guard count > 0,
            let known = try? JSONDecoder().decode(
                [String: String].self, from: Data(bytes[..<count]))
        else { return }
        // The name goes into a text the agent reads: only a run's id counts.
        runs = known.filter { AgentStateStore.isPlainName($0.value) && $0.value.utf8.count <= 64 }
    }

    func run(of key: [UInt8], hash: Data) -> String? { runs[Self.id(key, hash)] }

    mutating func add(_ run: String, key: [UInt8], hash: Data) {
        guard runs.count < Self.most else { return }
        runs[Self.id(key, hash)] = run
    }

    /// Never fails the save: it is for the reader of a joined text only.
    func write(to fd: Int32) {
        guard !runs.isEmpty, let data = try? JSONEncoder().encode(runs), data.count <= Self.maxBytes
        else { return }
        _ = data.withUnsafeBytes { fsetxattr(fd, Self.name, $0.baseAddress, $0.count, 0, 0) }
    }

    private static func id(_ key: [UInt8], _ hash: Data) -> String {
        SHA256.hash(data: Data(key) + [0] + hash).prefix(8).map { String(format: "%02x", $0) }
            .joined()
    }
}
