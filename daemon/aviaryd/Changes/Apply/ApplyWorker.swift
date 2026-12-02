import Darwin
import Foundation

/// One pass of the engine over a project: the forward operations of H19, their guarded
/// reversal (H22, H23) and the temporary-file rule of H33. One `FolderNames` cache per pass
/// (review A-5).
final class ApplyWorker {
    let root: ProjectRoot
    let preFolder: URL
    let checkpoint: ProjectRoot?
    let names = FolderNames()
    private(set) var kept: [KeptPath] = []
    /// Operations whose temporary file was left alone; recovery's Finish skips them.
    private(set) var unsettled: Set<Int> = []

    init(root: ProjectRoot, preFolder: URL, checkpoint: ProjectRoot?) {
        self.root = root
        self.preFolder = preFolder
        self.checkpoint = checkpoint
    }

    func keep(_ path: String, _ reason: String) {
        if !kept.contains(KeptPath(path: path, reason: reason)) {
            kept.append(KeptPath(path: path, reason: reason))
        }
    }

    // MARK: State

    func present(_ path: String) throws -> ProjectRoot.Present {
        try root.presentState(try RelativePath(path))
    }

    static func matches(_ present: ProjectRoot.Present, _ state: JournalPathState?) -> Bool {
        switch (present, state) {
        case (.absent, nil): return true
        case (.directory, .directory?): return true
        case (.file(let h1, let m1), .file(let h2, let m2)?): return h1 == h2 && m1 == m2
        default: return false
        }
    }

    /// Recovery's reading of one operation (H21): "equals after" is done, "equals before" is
    /// not done, anything else belongs to someone else.
    func classify(_ op: JournalOperation) -> RecoveryClass {
        guard let state = try? present(op.path) else { return .foreign }
        if Self.matches(state, op.after) { return .done }
        if Self.matches(state, op.before) { return .notDone }
        return .foreign
    }

    // MARK: Forward

    /// Carries out one operation through SafeFS. Every call checks the path against `before`
    /// on the file it acts on (H17 second check, AI-3), and every previous version goes to
    /// `pre/` before it leaves its name (H19, H33). `didAct` is called once the change is on
    /// disk, before the closing check.
    func perform(
        _ op: JournalOperation, source: String?, fault: FaultPoint, didAct: () -> Void
    ) throws {
        let path = try RelativePath(op.path)
        switch op.op {
        case .delete:
            guard case .file(let hash, let mode)? = op.before else { throw shapeError(op) }
            try root.unlinkFile(
                path, expected: hash,
                preserve: { [self] file in try save(file, seq: op.seq, mode: mode, hash: hash) },
                tempName: op.tempName, names: names, fault: fault)
            didAct()
        case .rmdir:
            try root.removeFolder(path, names: names, fault: fault)
            didAct()
        case .mkdir:
            _ = try root.makeFolder(path, names: names, fault: fault)
            didAct()
        case .write:
            guard case .file(let hash, let mode)? = op.after, let source, let checkpoint else {
                throw shapeError(op)
            }
            let agent = try checkpoint.openRegular(try RelativePath(source))
            guard try agent.sha256() == hash else {
                throw ApplyError.invalidState(
                    "The checkpoint file \(source) does not hold what the change set says.")
            }
            var quarantine = Self.startsWithShebang(agent)
            if case .file(let oldHash, let oldMode)? = op.before {
                quarantine = quarantine || (mode & 0o111 != 0 && oldMode & 0o111 == 0)
                try root.atomicWrite(
                    path, from: .descriptor(agent.descriptor.fd), mode: mode_t(mode),
                    replacing: true, expected: oldHash,
                    preserve: { [self] file in
                        try save(file, seq: op.seq, mode: oldMode, hash: oldHash)
                    },
                    tempName: op.tempName, quarantine: quarantine, names: names, fault: fault)
            } else {
                quarantine = quarantine || mode & 0o111 != 0
                try root.atomicWrite(
                    path, from: .descriptor(agent.descriptor.fd), mode: mode_t(mode),
                    replacing: false, tempName: op.tempName, quarantine: quarantine,
                    names: names, fault: fault)
            }
            didAct()
            // Closing check: the name holds exactly A.
            guard try root.presentState(path) == .file(hash: hash, mode: mode) else {
                throw SafeFSError.changed(path: op.path)
            }
        case .chmod:
            guard case .file(let hash, let from)? = op.before, case .file(_, let to)? = op.after
            else { throw shapeError(op) }
            // H19 and spec 9.8 step 6: a file that becomes executable gets the attribute.
            try root.guardedSetMode(
                path, hash: hash, from: from, to: to,
                quarantine: to & 0o111 != 0 && from & 0o111 == 0, names: names, fault: fault)
            didAct()
        }
    }

    /// The `preserve` step: the file must still have the mode of `before`; its copy goes to
    /// `pre/<seq>` and is checked against `hash`.
    private func save(_ file: RegularFile, seq: Int, mode: UInt16, hash: String) throws {
        guard UInt16(file.mode & 0o777) == mode else {
            throw SafeFSError.changed(path: file.path.description)
        }
        PreFolder.removeStale(preFolder, seq: seq)
        try root.copyOut(
            file, toFolder: preFolder.path, as: PreFolder.name(seq), expected: hash)
    }

    static func startsWithShebang(_ file: RegularFile) -> Bool {
        var bytes: [UInt8] = [0, 0]
        let count = bytes.withUnsafeMutableBytes { pread(file.descriptor.fd, $0.baseAddress, 2, 0) }
        return count == 2 && bytes == [UInt8(ascii: "#"), UInt8(ascii: "!")]
    }

    private func shapeError(_ op: JournalOperation) -> ApplyError {
        .invalidState("Operation \(op.seq) on \(op.path) has the wrong shape.")
    }

    // MARK: Reverse

    enum Reversal: Equatable {
        case restored
        case alreadyBefore
        /// Someone else changed the path since the apply wrote it; it is left alone for good.
        case kept
        /// The reversal failed for another reason (a full disk, a missing saved copy). It may
        /// work when tried again, so the caller leaves the journal interrupted (review B-1).
        case failed
    }

    /// Puts the state before `op` back, only while the path still holds exactly what the
    /// apply left there (H22, H23, AI-11). Anything else is listed in `kept` and left alone.
    func reverse(_ op: JournalOperation, fault: FaultPoint) -> Reversal {
        let state: ProjectRoot.Present
        do {
            state = try present(op.path)
        } catch {
            keep(op.path, SafeFSError.text(error))
            return .failed
        }
        if Self.matches(state, op.before) { return .alreadyBefore }
        guard Self.matches(state, op.after) else {
            keep(op.path, "changed after Aviary wrote it, so Aviary left it as it is")
            return .kept
        }
        do {
            let path = try RelativePath(op.path)
            switch op.op {
            case .delete:
                guard case .file(let hash, let mode)? = op.before,
                    let fd = PreFolder.open(preFolder, seq: op.seq, hash: hash)
                else {
                    keep(op.path, "the saved copy is missing or damaged")
                    return .failed
                }
                defer { Darwin.close(fd) }
                _ = try root.makeParentFolders(of: path, names: names, fault: fault)
                try root.atomicWrite(
                    path, from: .descriptor(fd), mode: mode_t(mode), replacing: false,
                    names: names, fault: fault)
            case .write:
                guard case .file(let newHash, let newMode)? = op.after else { return .failed }
                let check: (RegularFile) throws -> Void = { file in
                    guard UInt16(file.mode & 0o777) == newMode else {
                        throw SafeFSError.changed(path: op.path)
                    }
                }
                if case .file(let oldHash, let oldMode)? = op.before {
                    guard let fd = PreFolder.open(preFolder, seq: op.seq, hash: oldHash) else {
                        keep(op.path, "the saved copy is missing or damaged")
                        return .failed
                    }
                    defer { Darwin.close(fd) }
                    try root.atomicWrite(
                        path, from: .descriptor(fd), mode: mode_t(oldMode), replacing: true,
                        expected: newHash, preserve: check, names: names, fault: fault)
                } else {
                    try root.unlinkFile(
                        path, expected: newHash, preserve: check, names: names, fault: fault)
                }
            case .chmod:
                guard case .file(let hash, let from)? = op.before,
                    case .file(_, let to)? = op.after
                else { return .failed }
                try root.guardedSetMode(
                    path, hash: hash, from: to, to: from, quarantine: false, names: names,
                    fault: fault)
            case .mkdir:
                try root.removeFolder(path, names: names, fault: fault)
            case .rmdir:
                _ = try root.makeFolder(path, names: names, fault: fault)
            }
            return .restored
        } catch {
            keep(op.path, SafeFSError.text(error))
            // A file or name that changed between the check above and the act is someone
            // else's change, as when the check itself finds it.
            switch error as? SafeFSError {
            case .changed?, .collision?, .exists?: return .kept
            default: return .failed
            }
        }
    }

    // MARK: Temporary files (H33)

    /// Settles the temporary file of `op`, if one is left in the folder of its path. Removed
    /// only when it holds the operation's `after`. When it holds `before` it is the person's
    /// file: moved back with `RENAME_EXCL` when the name is free; when the name holds the
    /// agent's version after a swap, swapped back for Undo, or removed for Finish once the
    /// copy in `pre/` is checked. Anything else is listed and left.
    func settleTemporary(_ op: JournalOperation, choice: ResumeChoice) {
        guard let temp = op.tempName, let path = try? RelativePath(op.path),
            let parent = try? root.openParent(path)
        else { return }
        let folder = path.prefix(path.parts.count - 1)
        let shown = folder.isEmpty ? temp : folder + "/" + temp
        var st = stat()
        guard fstatat(parent.fd, temp, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        func leave(_ reason: String) {
            keep(shown, reason)
            unsettled.insert(op.seq)
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else {
            return leave("a temporary name holds something Aviary did not make; left as it is")
        }
        let fd = openat(parent.fd, temp, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return leave("a temporary file can't be read; left as it is") }
        let hash = try? SafeIO.sha256(fd, shown: shown)
        Darwin.close(fd)
        if case .file(let after, _)? = op.after, hash == after {
            if unlinkat(parent.fd, temp, 0) != 0 {
                leave("Aviary's temporary file could not be removed")
            }
            return
        }
        guard case .file(let before, _)? = op.before, hash == before else {
            return leave("a temporary file holds unknown content; left as it is")
        }
        let name: ProjectRoot.Present
        do {
            name = try root.presentState(path)
        } catch {
            return leave("your previous version is here; the name could not be read")
        }
        if name == .absent {
            if renameatx_np(parent.fd, temp, parent.fd, path.name, UInt32(RENAME_EXCL)) != 0 {
                leave("your previous version of \(op.path) is here; rename it to restore it")
            }
            return
        }
        guard Self.matches(name, op.after) else {
            return leave("your previous version of \(op.path) is here; rename it to restore it")
        }
        switch choice {
        case .undo:
            guard renameatx_np(parent.fd, temp, parent.fd, path.name, UInt32(RENAME_SWAP)) == 0
            else { return leave("your previous version of \(op.path) is here") }
            // The temporary name must now hold the agent's version, or the swap met another
            // program's save: swap again so its file keeps the name.
            let back = openat(parent.fd, temp, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            var swappedHash: String?
            if back >= 0 {
                swappedHash = try? SafeIO.sha256(back, shown: shown)
                Darwin.close(back)
            }
            if case .file(let after, _)? = op.after, swappedHash == after {
                unlinkat(parent.fd, temp, 0)
            } else {
                _ = renameatx_np(parent.fd, temp, parent.fd, path.name, UInt32(RENAME_SWAP))
                leave("your previous version of \(op.path) is here")
            }
        case .finish:
            guard let copy = PreFolder.open(preFolder, seq: op.seq, hash: before) else {
                return leave("your previous version of \(op.path) is here")
            }
            Darwin.close(copy)
            if unlinkat(parent.fd, temp, 0) != 0 {
                leave("Aviary's temporary file could not be removed")
            }
        }
    }
}
