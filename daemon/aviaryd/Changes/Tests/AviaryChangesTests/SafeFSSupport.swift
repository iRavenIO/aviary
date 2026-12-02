import Darwin
import Foundation

@testable import AviaryChanges

/// A temporary folder with a project root inside it and a folder outside the root. Removed by
/// `remove()`. Never under the real `~/.aviary` or the data folder.
final class SafeFSFixture {
    let base: String
    let rootPath: String
    let outside: String

    init() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "safefs-\(UUID().uuidString)"
        ).path
        try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: tmp).resolvingSymlinksInPath().path
        rootPath = base + "/project"
        outside = base + "/outside"
        try FileManager.default.createDirectory(atPath: rootPath, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: base)
    }

    static func identity(of path: String) -> FolderIdentity {
        var st = stat()
        precondition(lstat(path, &st) == 0)
        return FolderIdentity(st)
    }

    func open(forbidden: [FolderIdentity] = []) throws -> ProjectRoot {
        try ProjectRoot(path: rootPath, expected: Self.identity(of: rootPath), forbidden: forbidden)
    }

    func folder(_ relative: String) throws {
        try FileManager.default.createDirectory(
            atPath: rootPath + "/" + relative, withIntermediateDirectories: true)
    }

    func file(_ relative: String, _ text: String, in parent: String? = nil) throws {
        // Darwin calls keep the name's bytes; Foundation URLs may convert them to NFD.
        let path = (parent ?? rootPath) + "/" + relative
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o644))
        guard fd >= 0 else { throw SafeFSError.system(call: "open", path: path, errno: errno) }
        defer { Darwin.close(fd) }
        let bytes = Array(text.utf8)
        guard bytes.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == bytes.count
        else { throw SafeFSError.system(call: "write", path: path, errno: errno) }
    }

    func read(_ relative: String, in parent: String? = nil) -> String? {
        let path = (parent ?? rootPath) + "/" + relative
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The raw byte names in a folder of the root, sorted.
    func names(_ relative: String = "") -> [[UInt8]] {
        let path = relative.isEmpty ? rootPath : rootPath + "/" + relative
        guard let dir = opendir(path) else { return [] }
        defer { closedir(dir) }
        var result: [[UInt8]] = []
        while let entry = readdir(dir) {
            let length = Int(entry.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: &entry.pointee.d_name) { Array($0.prefix(length)) }
            if bytes != [0x2E] && bytes != [0x2E, 0x2E] { result.append(bytes) }
        }
        return result.sorted { $0.lexicographicallyPrecedes($1) }
    }

    func mode(_ relative: String) -> mode_t {
        var st = stat()
        precondition(lstat(rootPath + "/" + relative, &st) == 0)
        return st.st_mode & 0o7777
    }
}

/// Records the calls a FaultPoint sees and fails the call with index `failAt`.
final class FaultRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [SafeFSCall] = []
    let failAt: Int?
    let code: Int32

    init(failAt: Int? = nil, code: Int32 = ENOSPC) {
        self.failAt = failAt
        self.code = code
    }

    var calls: [SafeFSCall] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    var fault: FaultPoint {
        FaultPoint { [self] call, _ in
            lock.lock()
            defer { lock.unlock() }
            seen.append(call)
            return seen.count - 1 == failAt ? code : nil
        }
    }
}

func path(_ text: String) throws -> RelativePath {
    try RelativePath(text)
}
