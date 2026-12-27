import CryptoKit
import Darwin
import Foundation

/// What a run was given at its start: each kept file, and the text of the memory files
/// A save compares three states by it: the base, the stored
/// state of now and what the run has. No base, and a file missing in it, count as empty: then
/// nothing is lost, some lines may stand twice.
///
/// It belongs to the disk the run works on. So it is kept beside that disk,
/// `vms/<vm-id>/agent-state-base.json`, and goes with it; a run that takes a kept disk over
/// takes its base too. After a save the base is what the save took in: that is on the disk, and the
/// stored state knows of it. A second save from the disk then brings in only what came after.
public struct AgentStateBase: Sendable, Equatable {
    struct File: Sendable, Equatable {
        var mode: UInt32
        var size: UInt64
        /// SHA-256 of the bytes.
        var hash: Data
        /// The bytes of a memory file, at most `maxTextBytes`.
        var text: Data?
    }

    /// Keyed by the bytes of the path: two names that look equal can be two files in the guest.
    var files: [[UInt8]: File] = [:]

    /// The base of a run that began without a stored state.
    public init() {}

    /// The most bytes of one memory file that is joined by lines.
    static let maxTextBytes = 64 << 10
    /// The most memory text one base holds. A guest chooses the files; one past this has no text.
    static let maxAllTextBytes = 16 << 20
    static let fileName = "agent-state-base.json"
    /// The largest stored base that is read: 20,000 paths of 1,024 bytes and the texts, as JSON.
    static let maxStoredBytes = 128 << 20

    /// The base of the files of `index`, whose bytes are read from `fd`.
    init(_ index: [AgentStateStoredFile], fd: Int32, memoryPaths: [String]) throws {
        var texts = 0
        for file in index {
            var entry = File(mode: file.mode, size: file.size, hash: file.hash)
            if file.size <= UInt64(Self.maxTextBytes),
                texts + Int(file.size) <= Self.maxAllTextBytes,
                AgentStateMemoryReader.isMemory(file.path, memoryPaths: memoryPaths)
            {
                texts += Int(file.size)
                entry.text = try file.read(from: fd)
            }
            files[file.key] = entry
        }
    }

    private struct Stored: Codable {
        struct File: Codable {
            var path: String
            var mode: UInt32
            var size: UInt64
            var hash: Data
            var text: Data?
        }
        var version = 1
        var files: [File]
    }

    func encoded() throws -> Data {
        try JSONEncoder().encode(
            Stored(
                files: files.map { key, file in
                    Stored.File(
                        path: String(decoding: key, as: UTF8.self), mode: file.mode,
                        size: file.size, hash: file.hash, text: file.text)
                }))
    }

    init?(encoded: Data) {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: encoded),
            stored.version == 1
        else { return nil }
        for file in stored.files {
            files[Array(file.path.utf8)] = File(
                mode: file.mode, size: file.size, hash: file.hash, text: file.text)
        }
    }
}

/// One file of a stored state and where its bytes are.
struct AgentStateStoredFile: Sendable {
    let path: String
    let mode: UInt32
    let size: UInt64
    let hash: Data
    let offset: UInt64

    var key: [UInt8] { Array(path.utf8) }

    func read(from fd: Int32) throws -> Data {
        var reader = StoredReader(fd: fd)
        reader.offset = off_t(offset)
        return Data(try reader.takeUnhashed(Int(size)))
    }

    /// At most the last `count` bytes.
    func tail(_ count: Int, from fd: Int32) throws -> Data {
        let length = min(UInt64(count), size)
        var reader = StoredReader(fd: fd)
        reader.offset = off_t(offset + size - length)
        return Data(try reader.takeUnhashed(Int(length)))
    }
}

/// Lists the files of a state while its records go by, with the hash of each and the place of its
/// bytes in the stored form.
struct AgentStateIndexer {
    private(set) var files: [AgentStateStoredFile] = []
    private var open: (header: AgentStateFileHeader, offset: UInt64)?
    private var hasher = SHA256()
    /// The magic and the version come first.
    private var offset = UInt64(AgentStateStore.magic.count + 4)

    mutating func file(_ header: AgentStateFileHeader) {
        close()
        // The tag, the path with its length, the mode and the byte count.
        offset += UInt64(1 + 4 + header.path.utf8.count + 4 + 8)
        open = (header, offset)
        offset += header.byteCount
        hasher = SHA256()
    }

    mutating func bytes(_ data: Data) { hasher.update(data: data) }

    mutating func close() {
        guard let file = open else { return }
        files.append(
            AgentStateStoredFile(
                path: file.header.path, mode: file.header.mode, size: file.header.byteCount,
                hash: Data(hasher.finalize()), offset: file.offset))
        open = nil
    }

    mutating func take(_ event: AgentStateEvent) {
        switch event {
        case .file(let header): file(header)
        case .bytes(let data): bytes(data)
        case .end: close()
        }
    }
}

extension AgentStateStore {
    /// Keeps `base` beside the disk of the VM `vm`. Without it a later run on that disk joins with
    /// an empty base, so a failure is no error for the run. Never makes the VM's folder.
    public func keepBase(_ base: AgentStateBase, vm: String) {
        guard let dir = openVMFolder(vm) else { return }
        defer { Darwin.close(dir) }
        // The old base goes first: a wrong one would hide a change, a missing one hides nothing.
        _ = unlinkat(dir, AgentStateBase.fileName, 0)
        guard let data = try? base.encoded(), data.count <= AgentStateBase.maxStoredBytes else {
            return
        }
        let name = AgentStateBase.fileName + ".tmp"
        _ = unlinkat(dir, name, 0)
        let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let whole = (try? AgentStateWriter.write(Array(data), to: fd)) != nil && fsync(fd) == 0
        Darwin.close(fd)
        if !whole || renameat(dir, name, dir, AgentStateBase.fileName) != 0 {
            _ = unlinkat(dir, name, 0)
        }
    }

    /// The base kept beside the disk of the VM `vm`, or nil when there is none that can be read.
    public func keptBase(vm: String) -> AgentStateBase? {
        guard let dir = openVMFolder(vm) else { return nil }
        defer { Darwin.close(dir) }
        let fd = openat(
            dir, AgentStateBase.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_size <= off_t(AgentStateBase.maxStoredBytes)
        else { return nil }
        var reader = StoredReader(fd: fd)
        guard let bytes = try? reader.takeUnhashed(Int(info.st_size)) else { return nil }
        return AgentStateBase(encoded: Data(bytes))
    }

    private func openVMFolder(_ vm: String) -> Int32? {
        guard Self.isPlainName(vm) else { return nil }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = Darwin.open(storageRoot, flags)
        guard root >= 0 else { return nil }
        defer { Darwin.close(root) }
        let vms = openat(root, "vms", flags)
        guard vms >= 0 else { return nil }
        defer { Darwin.close(vms) }
        let folder = openat(vms, vm, flags)
        return folder >= 0 ? folder : nil
    }
}
