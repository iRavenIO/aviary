import ArgumentParser
import AviaryKit
import Darwin
import Foundation
import Synchronization

/// Files pasted into a real terminal go into the run (ruling I4 with the managing session's
/// rulings on review 2, amendment C34).
///
/// When the text of a bracketed paste is nothing but paths of files on the Mac (`PastePaths`)
/// that the CLI may take (`PasteFiles.allTaken`), the files outside the run's project folder are
/// handed to the daemon, which copies them into the run's inbox and answers their guest paths.
/// Those are sent in place of the Mac paths. A path inside the project folder is sent as it is:
/// the guest has the project at the same path. Any refusal or failure sends the paste as it was.
struct PasteImport: Sendable {
    /// The person's home folder, for a path that begins with `~/` and for `~/Library`.
    var home: String
    /// The run's project folder on the Mac, or nil when it cannot be told (then every paste
    /// passes as it was).
    var projectFolder: @Sendable () async -> String?
    /// Hands the open files to the daemon: the guest paths in the order of `files`, or why not.
    var importer:
        @Sendable (_ names: [String], _ files: [FileHandle]) async -> Result<
            [String], PasteImportFailure
        >
    /// The longest the whole work for one paste may take before the paste is sent as it was.
    var timeout: TimeInterval = 30
    /// How long the text of a paste is held for its end mark, in milliseconds.
    var heldWait: Int32 = 2000

    /// The environment variable that turns the taking of pasted files off.
    static let offVariable = "AVIARY_NO_PASTE_FILES"

    /// The help of `--no-paste-files`, the same for `aviary run` and `aviary attach`.
    static let optionHelp = ArgumentHelp(
        "Send pasted file paths as text: do not copy the files into the run.",
        discussion:
            "A paste that is only paths of readable files on the Mac (not hidden, not under "
            + "~/Library, not a link) copies those files into the run's inbox and sends their "
            + "paths in the VM. This option, or AVIARY_NO_PASTE_FILES=1, turns that off. "
            + "Default: pasted files are copied.")

    /// Whether pasted files are taken: on unless the option or the variable turns it off.
    static func isOn(option noPasteFiles: Bool, environment: [String: String]) -> Bool {
        !noPasteFiles && environment[offVariable] != "1"
    }

    /// What to send in place of the text of a paste.
    enum Outcome: Sendable, Equatable {
        /// The text as it was: a path was refused, the project folder is unknown, or every path
        /// lies in the project folder.
        case unchanged
        /// These bytes in place of the text (the paste marks are not part of them), after
        /// `files` files were handed over.
        case replaced([UInt8], files: Int)
        /// The text as it was, and why the files did not go in.
        case failed(String)
    }

    /// Does the work for a paste whose text was read as `paths`. Every check of the files is
    /// made here, off the session's thread and under the time limit.
    func resolve(_ paths: [String]) async -> Outcome {
        guard PasteFiles.allTaken(paths, home: home) else { return .unchanged }
        // Unknown project folder: nothing is copied (review 2, finding 2).
        guard let folder = await projectFolder(), folder.hasPrefix("/") else { return .unchanged }
        let copied = paths.indices.filter { !PastePaths.isInside(paths[$0], folder: folder) }
        if copied.isEmpty { return .unchanged }
        guard let files = PasteFiles.open(copied.map { paths[$0] }) else { return .unchanged }
        defer { for file in files { try? file.close() } }
        // The time limit or a cancel came first: nothing is handed over.
        if Task.isCancelled { return .unchanged }
        let names = copied.map { PasteFiles.lastPart(paths[$0]) }
        switch await importer(names, files) {
        case .failure(let failure):
            return .failed(failure.text)
        case .success(let guest):
            guard guest.count == copied.count, guest.allSatisfy(PasteFiles.isGuestPath) else {
                return .failed("the daemon's answer did not fit the files")
            }
            var out = paths
            for (slot, index) in copied.enumerated() { out[index] = guest[slot] }
            return .replaced(
                Array(out.map(PastePaths.quoted).joined(separator: " ").utf8), files: copied.count)
        }
    }

    /// The daemon behind `connection`, for the run `runId`. `projectFolder` is the run's
    /// project root when the caller knows it (`aviary run`); otherwise the daemon is asked once,
    /// at the first paste of files.
    static func live(
        connection: DaemonConnection, runId: String, home: String, projectFolder: String?
    ) -> PasteImport {
        let cache = Mutex<String?>(projectFolder)
        return PasteImport(
            home: home,
            projectFolder: {
                if let known = cache.withLock({ $0 }) { return known }
                // The run's record (`RunSummary`) carries only the working folder (`cwd`), not
                // the project root, so `aviary attach` uses the working folder. A project file
                // outside it is then copied rather than named: the safe side. When the daemon
                // cannot say, nil: every paste passes as it was.
                guard let run = try? await connection.getRun(runId) else { return nil }
                cache.withLock { $0 = run.cwd }
                return run.cwd
            },
            importer: { names, files in
                do {
                    let reply = try await connection.importFiles(
                        ImportFilesRequest(runId: runId, names: names), files: files)
                    guard reply.runId == runId else {
                        return .failure(
                            PasteImportFailure(text: "the daemon answered for another run"))
                    }
                    return .success(reply.paths)
                } catch let error as AviaryError {
                    return .failure(PasteImportFailure(text: error.description))
                } catch {
                    return .failure(
                        PasteImportFailure(text: "the files could not be handed to the run"))
                }
            })
    }
}

/// Why pasted files did not go into the run.
struct PasteImportFailure: Error, Sendable, Equatable {
    var text: String
}

/// The file side of a paste of paths.
enum PasteFiles {
    /// Top-level links of macOS that a path may pass through (`/tmp`, `/var`, `/etc` lead into
    /// `/private`). They belong to the system; no other link is followed anywhere in a path.
    static let systemLinks: Set<String> = ["/tmp", "/var", "/etc"]

    /// True when the CLI may take every path. Each is refused when: a part of it starts with
    /// `.` (a hidden file or folder, `.` and `..` too); it lies under `~/Library` (letter case
    /// ignored, as the Mac's disk ignores it); any part of it is a symbolic link, save the
    /// system's own top-level links; it is not an existing regular file; the person cannot read
    /// it. The paths are as parsed, with `~/` already expanded.
    static func allTaken(_ paths: [String], home: String) -> Bool {
        paths.allSatisfy { isTaken($0, home: home) }
    }

    static func isTaken(_ path: String, home: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty, !parts.contains(where: { $0.hasPrefix(".") }) else { return false }
        if home.hasPrefix("/"),
            PastePaths.isInside(path.lowercased(), folder: home.lowercased() + "/library")
        {
            return false
        }
        var prefix = ""
        var info = stat()
        for part in parts {
            prefix += "/" + part
            guard lstat(prefix, &info) == 0 else { return false }
            if info.st_mode & S_IFMT == S_IFLNK, !systemLinks.contains(prefix) { return false }
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return false }
        return access(path, R_OK) == 0
    }

    /// Opens each file read only, without following a link in its last part and without waiting
    /// on a FIFO; kept only when the handle is a regular file of at most the daemon's size
    /// limit. Nil when any one fails; then none stays open.
    static func open(_ paths: [String]) -> [FileHandle]? {
        var handles: [FileHandle] = []
        for path in paths {
            let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { break }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                Int64(info.st_size) <= FileImportLimits.maxFileBytes
            else {
                Darwin.close(fd)
                break
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            handles.append(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
        }
        guard handles.count == paths.count else {
            for handle in handles { try? handle.close() }
            return nil
        }
        return handles
    }

    /// The name of the file as the person sees it: the last part of the pasted path.
    static func lastPart(_ path: String) -> String {
        PastePaths.components(path).last ?? "file"
    }

    /// The form of a guest path the daemon answers (amendment C34):
    /// `/mnt/share/inbox/<n>-<name>`, `<n>` digits, `<name>` 1 to 100 of ASCII letters, digits,
    /// `.`, `-`, `_`.
    static func isGuestPath(_ path: String) -> Bool {
        let prefix = "/mnt/share/inbox/"
        guard path.hasPrefix(prefix) else { return false }
        let rest = Array(path.utf8.dropFirst(prefix.utf8.count))
        guard let dash = rest.firstIndex(of: UInt8(ascii: "-")), dash > 0, dash <= 20,
            rest[..<dash].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
        else { return false }
        let name = rest[(dash + 1)...]
        return !name.isEmpty && name.count <= FileImportLimits.maxNameCharacters
            && name.allSatisfy { byte in
                (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A)
                    || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2E || byte == 0x2D
                    || byte == 0x5F
            }
    }
}

/// The one answer of one paste's work: the first of the work, its time limit and a cancel
/// wins. The wake byte is written only while the session still owns the pipe.
final class PasteImportSlot: Sendable {
    private struct Inner {
        var outcome: PasteImport.Outcome?
        var delivered = false
        var wake: Int32
    }

    private let inner: Mutex<Inner>

    init(wake: Int32) { inner = Mutex(Inner(wake: wake)) }

    func deliver(_ outcome: PasteImport.Outcome, wakeByte: UInt8) {
        inner.withLock { inner in
            guard !inner.delivered else { return }
            inner.delivered = true
            inner.outcome = outcome
            if inner.wake >= 0 {
                var byte = wakeByte
                _ = Darwin.write(inner.wake, &byte, 1)
            }
        }
    }

    /// The answer once it came; nil before.
    func take() -> PasteImport.Outcome? {
        inner.withLock { inner in
            defer { inner.outcome = nil }
            return inner.outcome
        }
    }

    /// The session gave the paste up: a later answer is dropped and wakes nothing.
    func cancel() {
        inner.withLock {
            $0.delivered = true
            $0.outcome = nil
        }
    }

    /// The session is closing its pipe: no wake byte from now on.
    func disconnect() { inner.withLock { $0.wake = -1 } }
}
