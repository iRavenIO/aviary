import AviaryConfig
import AviaryKit
import CryptoKit
import Darwin
import Foundation

/// One row of the `projects` table, as project creation needs it.
public struct ProjectRecord: Sendable, Equatable {
    public let id: String
    public let path: String
    /// The name shown to the user: the folder's last component.
    public let name: String
    /// The device number of the folder's volume.
    public let volumeID: UInt64
    /// The inode of the folder.
    public let fileID: UInt64

    public init(id: String, path: String, name: String, volumeID: UInt64, fileID: UInt64) {
        self.id = id
        self.path = path
        self.name = name
        self.volumeID = volumeID
        self.fileID = fileID
    }
}

/// The three calls project creation makes on the `projects` table. The daemon connects it to
/// the storage queries; tests use a fake.
public protocol ProjectRecords: Sendable {
    func find(path: String) async throws(AviaryError) -> ProjectRecord?
    func find(id: String) async throws(AviaryError) -> ProjectRecord?
    func insert(_ record: ProjectRecord) async throws(AviaryError)
    /// Stores the folder identity of an existing project.
    func setIdentity(id: String, volumeID: UInt64, fileID: UInt64) async throws(AviaryError)
}

/// Creates a project for a folder, or returns the one that exists.
public struct ProjectCreation: Sendable {
    /// The most attempts at a free id. Each attempt hashes the path with a counter.
    public static let maxAttempts = 1000

    private let home: String
    private let root: ConfigRoot
    private let records: any ProjectRecords
    private let store: ConfigStore

    /// `root` is injected; the real `~/.aviary` is only ever passed by the daemon.
    public init(
        homeDirectory: String, root: ConfigRoot, records: any ProjectRecords,
        store: ConfigStore
    ) {
        self.home = homeDirectory
        self.root = root
        self.records = records
        self.store = store
    }

    /// The project of the root of `startingFolder`. A second call for the same root returns the
    /// same project and writes nothing, unless its Project file is gone.
    public func project(forFolder startingFolder: String) async throws(AviaryError)
        -> ProjectRecord
    {
        let folder = ProjectRoot.find(startingFolder: startingFolder, homeFolder: home)
        if let existing = try await records.find(path: folder) {
            // The row outlives its file when the user deletes the file or the settings folder
            // is replaced. Without the file no run of this folder can resolve its settings, so
            // the minimal file is written again. A file that is there is never touched.
            if let file = root.projectFilePath(id: existing.id),
                try await !store.read(path: file).exists
            {
                try await write(id: existing.id, name: existing.name, path: folder, to: file)
            }
            return try await refreshed(existing, folder: folder)
        }

        var info = stat()
        guard stat(folder, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw AviaryError(.notFound, message: "\(folder) is not a folder.")
        }
        if let known = try await adopted(folder: folder, info: info) { return known }
        let name = Self.nameStem(ofFolder: folder)
        for attempt in 0..<Self.maxAttempts {
            let id = Self.projectID(name: name, resolvedPath: folder, attempt: attempt)
            guard let file = root.projectFilePath(id: id) else { continue }
            if try await records.find(id: id) != nil { continue }
            if try await store.read(path: file).exists { continue }
            let title = Self.displayName(ofFolder: folder)
            try await write(id: id, name: title, path: folder, to: file)
            let record = ProjectRecord(
                id: id, path: folder, name: title, volumeID: UInt64(info.st_dev),
                fileID: UInt64(info.st_ino))
            try await records.insert(record)
            return record
        }
        throw AviaryError(.internal, message: "No free project id for \(folder).")
    }

    /// The project of a Project file that records this very folder and has no row: written by
    /// hand, or left when the data folder was deleted. It gets its row under
    /// its own id and is not touched. An invalid file counts too, so its errors still block the
    /// folder's runs.
    private func adopted(folder: String, info: stat) async throws(AviaryError) -> ProjectRecord? {
        guard let file = ProjectLookup.find(folder: folder, in: store.loader.load()),
            file.recordedProjectPath == folder, let id = file.projectID,
            try await records.find(id: id) == nil
        else { return nil }
        let record = ProjectRecord(
            id: id, path: folder, name: Self.displayName(ofFolder: folder),
            volumeID: UInt64(info.st_dev), fileID: UInt64(info.st_ino))
        try await records.insert(record)
        return record
    }

    /// The record with the identity the folder has now. A folder that was
    /// deleted and made again at the same path has a new inode; the run that starts now works
    /// on that folder, so the record follows it. A folder that cannot be read keeps its record.
    private func refreshed(_ existing: ProjectRecord, folder: String) async throws(AviaryError)
        -> ProjectRecord
    {
        var info = stat()
        guard stat(folder, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return existing }
        let volume = UInt64(info.st_dev)
        let file = UInt64(info.st_ino)
        if volume == existing.volumeID && file == existing.fileID { return existing }
        try await records.setIdentity(id: existing.id, volumeID: volume, fileID: file)
        return ProjectRecord(
            id: existing.id, path: existing.path, name: existing.name, volumeID: volume,
            fileID: file)
    }

    // MARK: Id rule

    /// The folder's last component, lowercased, every character outside `a-z0-9-` turned into
    /// `-`, runs of `-` joined, cut to 40 characters, `project` when empty.
    public static func nameStem(ofFolder folder: String) -> String {
        let last = (folder as NSString).lastPathComponent.lowercased()
        var out = ""
        for scalar in last.unicodeScalars {
            let ok = (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9")
            let ch: Character = ok ? Character(scalar) : "-"
            if ch == "-" && out.last == "-" { continue }
            out.append(ch)
        }
        var cut = String(out.prefix(40))
        // Edge dashes are kept out so the id reads `name-hex`, not `-hex`.
        while cut.hasPrefix("-") { cut.removeFirst() }
        while cut.hasSuffix("-") { cut.removeLast() }
        return cut.isEmpty ? "project" : cut
    }

    /// `<name>-<6 hex>`. The hex is the start of the SHA-256 of the path in UTF-8; attempt n > 0
    /// hashes the path followed by a NUL and n, so the id stays six hex digits.
    ///
    /// A longer suffix on a collision is not used: the Project
    /// schema pattern `^[^/]+-[0-9a-f]{6}$` refuses such ids.
    public static func projectID(name: String, resolvedPath: String, attempt: Int = 0) -> String {
        var input = Data(resolvedPath.utf8)
        if attempt > 0 {
            input.append(0)
            input.append(contentsOf: Array(String(attempt).utf8))
        }
        let hex = SHA256.hash(data: input).prefix(3).map { String(format: "%02x", $0) }.joined()
        return name + "-" + hex
    }

    static func displayName(ofFolder folder: String) -> String {
        let last = (folder as NSString).lastPathComponent
        return last.isEmpty ? "project" : last
    }

    // MARK: File

    /// Only the identity and the path; every other value is inherited. The strings are quoted
    /// as JSON strings, which YAML reads the same way.
    static func fileText(id: String, name: String, path: String) -> String {
        func quoted(_ s: String) -> String {
            let data = try? JSONEncoder().encode(s)
            return data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        }
        return """
            schema: 1
            kind: Project
            project:
              id: \(id)
              name: \(quoted(name))
              path: \(quoted(path))

            """
    }

    // Written through `ConfigStore.save` with the missing-file hash: it creates the folders at
    // 0700, the file at 0600, through a temporary file and a rename, and refuses links.
    private func write(
        id: String, name: String, path: String, to file: String
    ) async throws(AviaryError) {
        _ = try await store.save(
            path: file, text: Self.fileText(id: id, name: name, path: path),
            baseHash: ConfigStore.missingFileHash)
    }
}
