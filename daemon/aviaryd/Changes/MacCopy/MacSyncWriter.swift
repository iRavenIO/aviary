import CryptoKit
import Darwin
import Foundation

/// How a file reaches its place. Spike SE-1 decides whether the guest sees a rename in the
/// share; until it has run the writer uses a temporary name and a rename. An in-place write is
/// one more case here and one more branch in `MacSyncWriter.put`.
enum MacSyncWriteStrategy: Equatable, Sendable {
    /// A temporary name in the same folder, then a rename over the target (`atomicWrite`).
    case temporaryThenRename
}

/// What one call of the writer did.
enum MacSyncWriteResult: Equatable, Sendable {
    /// The sides took the Mac's state.
    case written
    /// The workspace no longer matched what the step was planned on. Nothing was written.
    case conflict
}

/// A refusal of the writer that SafeFS does not name.
enum MacSyncWriteError: Error, Equatable {
    /// The Mac's file is over `MacSyncPlan.maxFileBytes`.
    case tooLarge(path: String)
    /// A take (`force`) found no file on the Mac: the agent's file is never removed by a take.
    case macAbsent
    /// A take (`force`) found the path no longer changed on both sides.
    case notAConflict
}

/// Brings one path of a Mac folder into the workspace and the baseline (next version plan, E3).
///
/// Every file access goes through `ProjectRoot` of `Changes/SafeFS`: each part is opened with
/// `openat` and `O_NOFOLLOW`, so no link is followed at the target or in a parent, and a path
/// with a `.git` part is refused. Only regular files are read or replaced; a link, a folder or
/// a special file on any side is refused. The Mac's file is read once, from one descriptor,
/// and the same bytes go to both sides.
///
/// The workspace is written first and the baseline second. A failure between the two leaves
/// the workspace equal to the Mac and the baseline as it was, which the planner reads as
/// `adopt` on the next pass.
struct MacSyncWriter {
    let mac: ProjectRoot
    let base: ProjectRoot
    let work: ProjectRoot
    var strategy: MacSyncWriteStrategy = .temporaryThenRename
    /// Test hooks: a chosen SafeFS call on one side fails.
    var workFault: FaultPoint = .none
    var baseFault: FaultPoint = .none
    /// Test hook: runs after the workspace was checked against the baseline, before it is
    /// written.
    var beforeWorkWrite: (() -> Void)?

    init(
        mac: ProjectRoot, base: ProjectRoot, work: ProjectRoot,
        strategy: MacSyncWriteStrategy = .temporaryThenRename
    ) {
        self.mac = mac
        self.base = base
        self.work = work
        self.strategy = strategy
    }

    /// The step `bringIn`: the workspace and the baseline both take the Mac's state, a deletion
    /// removes the file on both sides. Unless `force` is set, the workspace must still equal
    /// the baseline (content and mode, or both absent); it is checked before the write and
    /// again by SafeFS around the rename (`expected`), and a difference makes the step a
    /// conflict with nothing written. `force` (used by `takeMacVersion`) skips that check
    /// only; every other refusal stays.
    func bringIn(_ text: String, force: Bool = false) throws -> MacSyncWriteResult {
        let path = try RelativePath(text)
        try ProjectRoot.refuseGit(path)
        let source = try readMac(path)
        let baseState = try regularOrAbsent(base, path)
        let baseHash = baseState == nil ? nil : try base.sha256(path)
        let workState = try regularOrAbsent(work, path)
        if !force {
            guard try sameAsBase(path, work: workState, base: baseState, baseHash: baseHash)
            else { return .conflict }
        } else {
            // Review N1 of stage E6: a take is judged on the three sides as they are now, not
            // on the notice the person saw. It never removes the agent's file, and it writes
            // only a path that is still a conflict: the Mac and the workspace both differ from
            // the baseline, and from each other.
            guard let source else { throw MacSyncWriteError.macAbsent }
            if let baseState, baseState.mode & 0o777 == source.mode & 0o777,
                baseHash == source.hash
            {
                throw MacSyncWriteError.notAConflict
            }
            if try sameAsBase(path, work: workState, base: baseState, baseHash: baseHash) {
                throw MacSyncWriteError.notAConflict
            }
            if let workState, workState.mode & 0o777 == source.mode & 0o777,
                try work.sha256(path) == source.hash
            {
                throw MacSyncWriteError.notAConflict
            }
        }
        let expected = force ? nil : baseHash
        // Review N2: the mode is checked again on the old file's descriptor, so a mode the
        // agent set since the check is not overwritten.
        let expectedMode = force ? nil : baseState?.mode
        let workExists = workState != nil
        beforeWorkWrite?()
        do {
            if let source {
                try put(
                    work, path, source, replacing: workExists, expected: expected,
                    expectedMode: expectedMode, workFault)
            } else if workExists {
                try work.unlinkFile(path, expected: expected, fault: workFault)
            }
        } catch let error as SafeFSError where !force && Self.isRace(error) {
            return .conflict
        }
        // E5: a further folder's copy is its own workspace; it was written just now.
        if work.identity != base.identity {
            try takeBase(path, source, baseExists: baseState != nil, baseHash: baseHash)
        }
        return .written
    }

    /// The step `adopt`: the workspace already equals the Mac, so only the baseline takes the
    /// Mac's state. When the workspace no longer equals the Mac, nothing is written.
    func adopt(_ text: String) throws -> MacSyncWriteResult {
        let path = try RelativePath(text)
        try ProjectRoot.refuseGit(path)
        let source = try readMac(path)
        let baseState = try regularOrAbsent(base, path)
        let baseHash = baseState == nil ? nil : try base.sha256(path)
        let workState = try regularOrAbsent(work, path)
        switch (source, workState) {
        case (nil, nil):
            break
        case (let source?, let state?):
            guard state.mode & 0o777 == source.mode & 0o777,
                try work.sha256(path) == source.hash
            else { return .conflict }
        default:
            return .conflict
        }
        try takeBase(path, source, baseExists: baseState != nil, baseHash: baseHash)
        return .written
    }

    // MARK: Steps

    /// The Mac's file, read once.
    struct Source {
        let bytes: [UInt8]
        let mode: mode_t
        let hash: String
    }

    /// The size and mode of a regular file on one side.
    struct State: Equatable {
        let size: Int64
        let mode: mode_t
    }

    /// The baseline takes the Mac's state. The baseline is Aviary's own copy: its hash is
    /// still checked, so a change made to it since the read is not overwritten unseen.
    private func takeBase(
        _ path: RelativePath, _ source: Source?, baseExists: Bool, baseHash: String?
    ) throws {
        if let source {
            try put(
                base, path, source, replacing: baseExists, expected: baseHash, expectedMode: nil,
                baseFault)
        } else if baseExists {
            try base.unlinkFile(path, expected: baseHash, fault: baseFault)
        }
    }

    /// Writes `source` at `path` on one side, creating the missing parent folders. With
    /// `expectedMode`, the file replaced must still have those permission bits, read on its
    /// descriptor after its hash; otherwise the write throws `changed`.
    private func put(
        _ side: ProjectRoot, _ path: RelativePath, _ source: Source, replacing: Bool,
        expected: String?, expectedMode: mode_t?, _ fault: FaultPoint
    ) throws {
        let shown = text(path)
        let checkMode: ((RegularFile) throws -> Void)? = expectedMode.map { mode in
            { file in
                var info = stat()
                guard fstat(file.descriptor.fd, &info) == 0 else {
                    throw SafeFSError.system(call: "fstat", path: shown, errno: errno)
                }
                guard info.st_mode & 0o777 == mode & 0o777 else {
                    throw SafeFSError.changed(path: shown)
                }
            }
        }
        switch strategy {
        case .temporaryThenRename:
            _ = try side.makeParentFolders(of: path, fault: fault)
            try side.atomicWrite(
                path, from: .bytes(source.bytes), mode: source.mode, replacing: replacing,
                expected: expected, preserve: checkMode, fault: fault)
        }
    }

    /// Reads the Mac's regular file at `path`, or nil when it is absent. A link, a folder or a
    /// special file throws, as does a file over the size limit, even when it grows while it is
    /// read.
    private func readMac(_ path: RelativePath) throws -> Source? {
        guard try regularOrAbsent(mac, path) != nil else { return nil }
        let file = try mac.openRegular(path)
        let limit = MacSyncPlan.maxFileBytes
        guard file.size <= limit else { throw MacSyncWriteError.tooLarge(path: text(path)) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(file.size))
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        var offset: off_t = 0
        while true {
            let count = chunk.withUnsafeMutableBytes {
                pread(file.descriptor.fd, $0.baseAddress, $0.count, offset)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw SafeFSError.system(call: "pread", path: text(path), errno: errno)
            }
            if count == 0 { break }
            bytes.append(contentsOf: chunk[0..<count])
            offset += off_t(count)
            guard Int64(bytes.count) <= limit else {
                throw MacSyncWriteError.tooLarge(path: text(path))
            }
        }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return Source(bytes: bytes, mode: file.mode & 0o777, hash: hash)
    }

    /// The state of a regular file at `path`, or nil when absent. A link, a folder or a special
    /// file at the target, or a link or file in a parent, throws.
    private func regularOrAbsent(_ side: ProjectRoot, _ path: RelativePath) throws -> State? {
        switch try side.entry(path) {
        case .absent:
            return nil
        case .regular(let size, let mode):
            return State(size: size, mode: mode)
        case .other:
            // Read once more without following, to name a link as a link.
            _ = try side.openRegular(path)
            throw SafeFSError.notRegular(path: text(path))
        }
    }

    /// True when the workspace holds what the baseline holds: both absent, or the same mode
    /// and the same content.
    private func sameAsBase(
        _ path: RelativePath, work: State?, base: State?, baseHash: String?
    ) throws -> Bool {
        switch (work, base) {
        case (nil, nil):
            return true
        case (let work?, let base?):
            guard work.size == base.size, work.mode & 0o777 == base.mode & 0o777 else {
                return false
            }
            return try self.work.sha256(path) == baseHash
        default:
            return false
        }
    }

    /// The SafeFS errors that mean the workspace changed between the check and the rename.
    private static func isRace(_ error: SafeFSError) -> Bool {
        switch error {
        case .changed, .exists, .missing: return true
        default: return false
        }
    }

    private func text(_ path: RelativePath) -> String { path.description }
}
