import AviaryKit
import Foundation
import Synchronization

@testable import AviaryConfig

/// Files, folders and symbolic links in memory, for the configuration store's tests (plan task
/// 28). It can fail, or crash, at any step of an atomic save, and can change a file "from
/// outside" when a step starts.
///
/// A crash is a process that dies at that step: the step's work is left as it was (a write
/// leaves half its bytes), and every later call fails, so the store cannot clean up. `restart()`
/// is the next launch.
final class StoreFakeFileSystem: ConfigStoreFileSystem {
    enum Entry: Equatable {
        case file(Data, mode: Int)
        case directory(mode: Int)
        case link(to: String)
    }

    enum FailureMode {
        /// The step fails with an error; the process keeps running.
        case error
        /// The process dies during the step.
        case crash
    }

    struct State {
        var entries: [String: Entry] = ["/": .directory(mode: 0o755)]
        var failure: (step: AtomicSaveStep, mode: FailureMode)?
        var crashed = false
        /// Written to `path` when `step` starts, as if another program saved the file then.
        var externalWrite: (step: AtomicSaveStep, path: String, data: Data)?
        var steps: [AtomicSaveStep] = []
    }

    let state = Mutex(State())

    init(files: [String: String] = [:], directories: [String] = []) {
        state.withLock { state in
            for folder in directories { Self.addFolder(folder, to: &state) }
            for (path, text) in files {
                Self.addFolder(Self.parent(of: path), to: &state)
                state.entries[path] = .file(Data(text.utf8), mode: 0o644)
            }
        }
    }

    // MARK: Test controls

    func fail(at step: AtomicSaveStep, _ mode: FailureMode) {
        state.withLock { $0.failure = (step, mode) }
    }

    func writeExternally(_ text: String, to path: String, when step: AtomicSaveStep) {
        state.withLock { $0.externalWrite = (step, path, Data(text.utf8)) }
    }

    /// The next launch: no failure planned, and calls work again.
    func restart() {
        state.withLock { state in
            state.crashed = false
            state.failure = nil
            state.steps = []
        }
    }

    func put(_ text: String, at path: String, mode: Int = 0o644) {
        state.withLock { state in
            Self.addFolder(Self.parent(of: path), to: &state)
            state.entries[path] = .file(Data(text.utf8), mode: mode)
        }
    }

    func link(_ path: String, to target: String) {
        state.withLock { state in
            Self.addFolder(Self.parent(of: path), to: &state)
            state.entries[path] = .link(to: target)
        }
    }

    func entry(_ path: String) -> Entry? { state.withLock { $0.entries[path] } }

    func text(_ path: String) -> String? {
        guard case .file(let data, _) = entry(path) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func mode(_ path: String) -> Int? {
        switch entry(path) {
        case .file(_, let mode), .directory(let mode): return mode
        default: return nil
        }
    }

    var steps: [AtomicSaveStep] { state.withLock { $0.steps } }

    /// The names in `folder`.
    func names(in folder: String) -> [String] {
        state.withLock { Self.children(of: folder, in: $0.entries) }
    }

    // MARK: ConfigFileSystem (follows links, like the loader's real file system)

    func itemKind(atPath path: String) -> FileItemKind {
        state.withLock { state in
            switch Self.resolved(path, in: state.entries).map({ state.entries[$0] }) {
            case .directory?: return .directory
            case .file?: return .other
            default: return .missing
            }
        }
    }

    func readFile(atPath path: String) -> ConfigFileRead {
        state.withLock { state in
            switch Self.resolved(path, in: state.entries).map({ state.entries[$0] }) {
            case .file(let data, _)?: return .contents(data)
            case .directory?: return .unreadable(reason: "it is a folder")
            default: return .missing
            }
        }
    }

    func directoryEntries(atPath path: String) -> [String]? {
        state.withLock { state in
            guard let target = Self.resolved(path, in: state.entries),
                case .directory = state.entries[target]
            else { return nil }
            return Self.children(of: target, in: state.entries)
        }
    }

    func createDirectory(atPath path: String, permissions: Int) throws(AviaryError) {
        state.withLock { Self.addFolder(path, mode: permissions, to: &$0) }
    }

    func permissions(atPath path: String) -> Int? {
        state.withLock { state in
            switch Self.resolved(path, in: state.entries).map({ state.entries[$0] }) {
            case .file(_, let mode)?, .directory(let mode)?: return mode
            default: return nil
            }
        }
    }

    func setPermissions(_ permissions: Int, atPath path: String) throws(AviaryError) {
        try state.withLock { (state: inout State) throws(AviaryError) in
            guard let target = Self.resolved(path, in: state.entries) else {
                throw Self.error("no such item", path)
            }
            try Self.setMode(permissions, at: target, in: &state)
        }
    }

    // MARK: No-follow calls of the loader and the store (never follow a link at the path)

    func linkKind(atPath path: String) -> StoreItemKind {
        state.withLock { state in
            switch state.entries[path] {
            case nil: return .missing
            case .file: return .file
            case .directory: return .directory
            case .link: return .symbolicLink
            }
        }
    }

    func namesIgnoreCase(atPath path: String) -> Bool { false }

    func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead {
        state.withLock { state in
            switch state.entries[path] {
            case nil: return .missing
            case .file(let data, _): return .contents(data)
            case .directory: return .unreadable(reason: "it is a folder")
            case .link: return .unreadable(reason: "it is a symbolic link")
            }
        }
    }

    func makeDirectory(atPath path: String, permissions: Int) throws(AviaryError) {
        try state.withLock { (state: inout State) throws(AviaryError) in
            try Self.requireAlive(state)
            guard state.entries[path] == nil else { throw Self.error("already exists", path) }
            guard case .directory = state.entries[Self.parent(of: path)] else {
                throw Self.error("no parent folder", path)
            }
            state.entries[path] = .directory(mode: permissions)
        }
    }

    func setPermissionsWithoutFollowingLinks(_ permissions: Int, atPath path: String)
        throws(AviaryError)
    {
        try state.withLock { (state: inout State) throws(AviaryError) in
            try Self.requireAlive(state)
            try Self.setMode(permissions, at: path, in: &state)
        }
    }

    func createExclusiveFile(atPath path: String, permissions: Int) throws(AviaryError) {
        try state.withLock { (state: inout State) throws(AviaryError) in
            try Self.begin(.createTemporary, &state)
            guard state.entries[path] == nil else { throw Self.error("already exists", path) }
            guard case .directory = state.entries[Self.parent(of: path)] else {
                throw Self.error("no parent folder", path)
            }
            state.entries[path] = .file(Data(), mode: permissions)
        }
    }

    func write(_ data: Data, toFileAtPath path: String) throws(AviaryError) {
        try state.withLock { (state: inout State) throws(AviaryError) in
            guard case .file(_, let mode) = state.entries[path] else {
                throw Self.error("not a file", path)
            }
            try Self.requireAlive(state)
            if state.failure?.step == .write {
                // A failed or interrupted write leaves part of the bytes behind.
                state.entries[path] = .file(Data(data.prefix(data.count / 2)), mode: mode)
            }
            try Self.begin(.write, &state)
            state.entries[path] = .file(data, mode: mode)
        }
    }

    func synchronizeFile(atPath path: String) throws(AviaryError) {
        try state.withLock { (state: inout State) throws(AviaryError) in
            try Self.begin(.synchronizeFile, &state)
            guard case .file = state.entries[path] else { throw Self.error("not a file", path) }
        }
    }

    func rename(_ source: String, to destination: String) throws(AviaryError) {
        try state.withLock { (state: inout State) throws(AviaryError) in
            try Self.begin(.rename, &state)
            guard let moved = state.entries[source] else { throw Self.error("missing", source) }
            if case .directory = state.entries[destination] {
                throw Self.error("is a folder", destination)
            }
            state.entries[source] = nil
            state.entries[destination] = moved
        }
    }

    func synchronizeDirectory(atPath path: String) throws(AviaryError) {
        try state.withLock { (state: inout State) throws(AviaryError) in
            try Self.begin(.synchronizeFolder, &state)
            guard case .directory = state.entries[path] else {
                throw Self.error("not a folder", path)
            }
        }
    }

    func removeFile(atPath path: String) throws(AviaryError) {
        try state.withLock { (state: inout State) throws(AviaryError) in
            try Self.requireAlive(state)
            switch state.entries[path] {
            case .directory: throw Self.error("is a folder", path)
            default: state.entries[path] = nil
            }
        }
    }

    // MARK: Helpers

    /// Starts `step`: the outside write planned for it, then the planned failure.
    private static func begin(_ step: AtomicSaveStep, _ state: inout State) throws(AviaryError) {
        try requireAlive(state)
        state.steps.append(step)
        if let write = state.externalWrite, write.step == step {
            let mode: Int
            if case .file(_, let old) = state.entries[write.path] {
                mode = old
            } else {
                mode = 0o644
            }
            state.entries[write.path] = .file(write.data, mode: mode)
            state.externalWrite = nil
        }
        guard let failure = state.failure, failure.step == step else { return }
        if failure.mode == .crash { state.crashed = true }
        throw AviaryError(.internal, message: "Injected failure at \(step.rawValue).")
    }

    private static func requireAlive(_ state: State) throws(AviaryError) {
        if state.crashed { throw AviaryError(.internal, message: "The process has crashed.") }
    }

    private static func setMode(_ mode: Int, at path: String, in state: inout State)
        throws(AviaryError)
    {
        switch state.entries[path] {
        case .file(let data, _): state.entries[path] = .file(data, mode: mode)
        case .directory: state.entries[path] = .directory(mode: mode)
        default: throw error("no file or folder", path)
        }
    }

    /// `path` with links at its last component followed.
    private static func resolved(_ path: String, in entries: [String: Entry]) -> String? {
        var current = path
        for _ in 0..<8 {
            guard let entry = entries[current] else { return nil }
            guard case .link(let target) = entry else { return current }
            current = target
        }
        return nil
    }

    private static func children(of folder: String, in entries: [String: Entry]) -> [String] {
        let prefix = folder == "/" ? "/" : folder + "/"
        return entries.keys.compactMap { key -> String? in
            guard key.hasPrefix(prefix), key != folder else { return nil }
            let rest = key.dropFirst(prefix.count)
            return rest.isEmpty || rest.contains("/") ? nil : String(rest)
        }.sorted()
    }

    private static func addFolder(_ path: String, mode: Int = 0o755, to state: inout State) {
        var folder = path
        var missing: [String] = []
        while folder != "/" && state.entries[folder] == nil {
            missing.append(folder)
            folder = parent(of: folder)
        }
        for item in missing { state.entries[item] = .directory(mode: mode) }
    }

    static func parent(of path: String) -> String {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        return parent.isEmpty ? "/" : parent
    }

    private static func error(_ problem: String, _ path: String) -> AviaryError {
        AviaryError(.internal, message: "\(path): \(problem).")
    }
}
