import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation

/// Turns the checked output of av-diff into the rows of one change set (H11 to H15) and
/// stores them in one transaction. The daemon is the one source of the excluded patterns: it
/// sends them to av-diff and checks every path again itself (H13, MC-11).
public struct ChangeSetBuilder: Sendable {
    public var exclusions: Exclusions
    public var protected: ProtectedPaths
    /// The VM-local folder names of spec 9.4, with `run.filesystem.vmLocal`.
    public var vmLocal: [String]
    /// Aviary's own paths in a workspace, skipped by av-diff.
    public var aviaryFiles: [String]

    /// The VM-local folders of spec 9.4.
    public static let defaultVMLocal = [
        "node_modules", ".venv", "venv", "target", ".gradle", "DerivedData", "__pycache__",
        ".pytest_cache",
    ]

    public init(
        exclusions: Exclusions, protected: ProtectedPaths,
        vmLocal: [String] = ChangeSetBuilder.defaultVMLocal, aviaryFiles: [String] = []
    ) {
        self.exclusions = exclusions
        self.protected = protected
        self.vmLocal = vmLocal
        self.aviaryFiles = aviaryFiles
    }

    // MARK: Start message

    /// The built-in names of spec 9.11, in the wire form, with the reasons of
    /// `Exclusions.builtInReason`. The three auth files need no pattern: av-diff reads them
    /// for a token itself (H13).
    static let builtInPatterns: [DiffPattern] = {
        var list = [".env.example", ".env.sample", ".env.template"].map {
            DiffPattern(pattern: $0, reason: "kept", keep: true, filesOnly: true)
        }
        let env = "an environment file"
        let key = "a key or certificate file"
        let ssh = "an SSH key"
        let credentials = "a credentials file"
        list += [".env", ".env.*"].map { DiffPattern(pattern: $0, reason: env, filesOnly: true) }
        list += ["*.pem", "*.key", "*.p12", "*.pfx", "*.jks", "*.keystore"].map {
            DiffPattern(pattern: $0, reason: key, filesOnly: true)
        }
        list += ["id_rsa*", "id_ecdsa*", "id_ed25519*"].map {
            DiffPattern(pattern: $0, reason: ssh, filesOnly: true)
        }
        list += [".netrc", ".git-credentials"].map {
            DiffPattern(pattern: $0, reason: credentials, filesOnly: true)
        }
        return list
    }()

    /// The start message of the tree mode.
    public func startMessage(treeSeconds: Int? = nil) -> DiffStart {
        let extra = exclusions.extraPatterns.map {
            DiffPattern(pattern: $0, reason: "matches the exclude pattern \($0)")
        }
        return DiffStart(
            exclude: Self.builtInPatterns + extra, vmLocal: vmLocal, aviaryFiles: aviaryFiles,
            treeSeconds: treeSeconds)
    }

    // MARK: Rows

    /// The rows of one change set, all `pending`.
    public func changes(from output: DiffTreeOutput, changesetId: String) -> [Change] {
        output.changes.map { change(from: $0, changesetId: changesetId) }
    }

    func change(from record: DiffChangeRecord, changesetId: String) -> Change {
        let paths = [record.path, record.from].compactMap { $0 }
        let hidden = paths.contains(where: \.hasHiddenCharacters)
        if let reason = excludedReason(record) {
            // Name only: no hash, no mode, no diff (H12, AI-12).
            var flags: Set<ChangeFlag> = [.notAppliable]
            if hidden || record.flags.contains(.hiddenChars) { flags.insert(.hiddenChars) }
            if record.flags.contains(.ignored) { flags.insert(.ignored) }
            return Change(
                changesetId: changesetId, path: record.path.storedKey, kind: record.kind,
                flags: flags, oldPath: record.from?.storedKey, reason: reason)
        }
        var flags = record.flags
        if hidden { flags.insert(.hiddenChars) }
        let protectedByRule = paths.contains { path in path.text.map(protected.matches) ?? false }
        if protectedByRule || !flags.isDisjoint(with: [.executableAdded, .symlink, .hiddenChars]) {
            flags.insert(.protected)
        }
        return Change(
            changesetId: changesetId, path: record.path.storedKey, kind: record.kind,
            flags: flags, oldPath: record.from?.storedKey, reason: record.reason,
            baseHash: record.baseHash, agentHash: record.headHash,
            mode: record.headMode, decision: .pending)
    }

    /// The reason a record lists an excluded name: av-diff's, or the daemon's own check of
    /// every path (H13). The daemon's check of an `.npmrc`, `.pypirc` or `.yarnrc.yml` by name
    /// alone is left out: whether such a file holds a token is read from its content by
    /// av-diff, and checked again before any write.
    /// Spec is silent: where av-diff and the daemon disagree, the daemon's exclusion wins.
    func excludedReason(_ record: DiffChangeRecord) -> String? {
        if record.excluded { return record.reason }
        for path in [record.path, record.from].compactMap({ $0 }) {
            guard let text = path.text else { continue }
            if let reason = exclusions.reason(forPath: text, isFolder: record.headType == .folder),
                reason != Exclusions.authFileByNameReason
            {
                return reason
            }
        }
        return nil
    }

    // MARK: Store

    /// Runs av-diff over `base` and `head` and stores the change set and its rows in one
    /// transaction. On any failure nothing is written and the `DiffFailure` is thrown.
    @discardableResult
    public func make(
        helper: DiffHelper, base: String, head: String, database: AviaryDatabase,
        changeSetId: String, runId: RunID, checkpointN: Int, incomplete: Bool,
        createdAt: EpochMicroseconds
    ) async throws -> ChangeSet {
        let output = try await helper.tree(base: base, head: head, start: startMessage())
        let rows = changes(from: output, changesetId: changeSetId)
        let set = ChangeSet(
            id: changeSetId, runId: runId, checkpointN: checkpointN, state: .pending,
            incomplete: incomplete, stats: ChangeSetStats(counting: rows), createdAt: createdAt)
        return try await database.write { db in
            try db.insertChangeSet(set, changes: rows)
        }
    }
}
