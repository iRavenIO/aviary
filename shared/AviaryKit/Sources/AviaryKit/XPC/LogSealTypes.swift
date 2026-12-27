import Foundation

// `aviary log reseal`: one daemon call that appends a new
// seal over every run head and the installation head with the present keys. Protocol 50.
// `aviary log keys`: the public keys of the daemon's key store. Protocol 50.

/// A run that the reseal did not seal, and why.
public struct ResealSkip: Codable, Sendable, Equatable {
    public var runId: String
    public var reason: String

    public init(runId: String, reason: String) {
        self.runId = runId
        self.reason = reason
    }
}

/// The reply of `resealLog`.
public struct ResealLogReply: Codable, Sendable, Equatable {
    /// How many seals were written.
    public var sealed: Int
    /// The runs not sealed, with the reason.
    public var skipped: [ResealSkip]
    /// Why the installation log was not sealed, or nil.
    public var installSkipped: String?

    public init(sealed: Int, skipped: [ResealSkip] = [], installSkipped: String? = nil) {
        self.sealed = sealed
        self.skipped = skipped
        self.installSkipped = installSkipped
    }
}

/// One public seal key of the daemon's key store.
public struct LogKey: Codable, Sendable, Equatable {
    /// `ml-dsa-87` or `ecdsa-p384-sha384`.
    public var alg: String
    /// `sha384:<hex>` of the raw public key.
    public var keyId: String
    /// The raw public key, base64.
    public var publicKey: String

    public init(alg: String, keyId: String, publicKey: String) {
        self.alg = alg
        self.keyId = keyId
        self.publicKey = publicKey
    }
}

/// The reply of `logKeys`: the present public keys of this Mac's key store, which a
/// verifier trusts. Never read from the database it checks.
public struct LogKeysReply: Codable, Sendable, Equatable {
    public var keys: [LogKey]

    public init(keys: [LogKey]) { self.keys = keys }

    public init(_ keys: [SealVerifyingKey]) {
        self.keys = keys.map {
            LogKey(
                alg: $0.algorithm.rawValue, keyId: $0.keyId,
                publicKey: $0.rawRepresentation.base64EncodedString())
        }
    }

    /// The keys a verifier may trust. The `key_id` is computed again from each key's bytes; an
    /// entry whose algorithm is unknown, whose key does not parse or whose `keyId` is not its
    /// key's is left out, so a wrong reply can never add a key under a borrowed id.
    public func trustedKeys() -> [SealVerifyingKey] {
        keys.compactMap { entry in
            guard let alg = SealAlgorithm(rawValue: entry.alg),
                let raw = Data(base64Encoded: entry.publicKey),
                let key = try? SealVerifyingKey(algorithm: alg, rawRepresentation: raw),
                key.keyId == entry.keyId
            else { return nil }
            return key
        }
    }
}

// `aviary verify` and `aviary run export` (L5-B): the daemon
// gives the inputs of `LogVerifier` for one run. Protocol 51.

/// The request of `exportRun`. A nil `runId` asks for the ids of the runs only.
public struct ExportRunRequest: Codable, Sendable, Equatable {
    public var runId: String?
    /// Before the read, seal the run's head and the installation head, so the data ends
    /// sealed. An export asks for it; `aviary verify` does not.
    public var seal: Bool

    public init(runId: String?, seal: Bool = false) {
        self.runId = runId
        self.seal = seal
    }
}

/// One record of a run as stored.
public struct ExportRecord: Codable, Sendable, Equatable {
    /// The canonical bytes as stored; nil for a record made before the chain existed.
    public var bytes: Data?
    /// The stored hash; nil for a record made before the chain existed.
    public var hash: String?
    /// The event as its columns hold it.
    public var columns: Event

    public init(bytes: Data?, hash: String?, columns: Event) {
        self.bytes = bytes
        self.hash = hash
        self.columns = columns
    }
}

/// One installation log entry as stored.
public struct ExportInstallEntry: Codable, Sendable, Equatable {
    public var id: Int
    public var kind: String
    public var runId: String?
    public var ts: Int64
    public var body: Data
    public var hash: String
    public var prevHash: String

    public init(
        id: Int, kind: String, runId: String?, ts: Int64, body: Data, hash: String,
        prevHash: String
    ) {
        self.id = id
        self.kind = kind
        self.runId = runId
        self.ts = ts
        self.body = body
        self.hash = hash
        self.prevHash = prevHash
    }
}

/// The reply of `exportRun`: what `LogVerifier` reads for one run. With no run asked for,
/// `runId` is empty, `records` is empty and only `existingRuns`, the keys and the log are set.
public struct ExportRunReply: Codable, Sendable, Equatable {
    public var runId: String
    public var deviceId: String
    /// The run is live (queued, starting, running or paused).
    public var live: Bool
    /// The time of the read, microseconds.
    public var now: Int64
    public var records: [ExportRecord]
    /// The seals of the run, then the seals of the installation log (canonical bytes).
    public var seals: [Data]
    /// The whole installation log, in id order.
    public var installLog: [ExportInstallEntry]
    /// The ids of every run that exists.
    public var existingRuns: [String]
    /// The keys that are both in the daemon's key store and logged by a `key-made` entry.
    public var keys: LogKeysReply
    /// Logged keys that the key store does not hold, by key id; reported, never trusted.
    public var untrustedKeys: [String]
    /// Why the key store gave no keys, or nil.
    public var keysNote: String?

    public init(
        runId: String, deviceId: String, live: Bool, now: Int64, records: [ExportRecord],
        seals: [Data], installLog: [ExportInstallEntry], existingRuns: [String],
        keys: LogKeysReply, untrustedKeys: [String] = [], keysNote: String? = nil
    ) {
        self.runId = runId
        self.deviceId = deviceId
        self.live = live
        self.now = now
        self.records = records
        self.seals = seals
        self.installLog = installLog
        self.existingRuns = existingRuns
        self.keys = keys
        self.untrustedKeys = untrustedKeys
        self.keysNote = keysNote
    }
}

/// The request of `noteExport`: an export file was written; the daemon writes one
/// installation log entry of kind `export`.
public struct NoteExportRequest: Codable, Sendable, Equatable {
    public var runId: String
    /// `sha384:<hex>` of the file.
    public var fileSha384: String

    public init(runId: String, fileSha384: String) {
        self.runId = runId
        self.fileSha384 = fileSha384
    }
}

/// The reply of `noteExport`: the id of the installation log entry.
public struct NoteExportReply: Codable, Sendable, Equatable {
    public var entryId: Int

    public init(entryId: Int) { self.entryId = entryId }
}

// The marks of the newest sealed heads. Protocol 58.

/// A mark that the log does not hold. With no `runId`: the one of the installation log.
public struct LogMarkRefusal: Codable, Sendable, Equatable {
    public var runId: String?
    /// The newest head that was sealed. Nil when the Keychain has no mark and should have one.
    public var markHead: String?
    public var markSeq: Int64?
    /// Where that chain ends now; 0 when it has no record.
    public var newHead: String
    public var newSeq: Int64

    public init(
        runId: String?, markHead: String?, markSeq: Int64?, newHead: String, newSeq: Int64
    ) {
        self.runId = runId
        self.markHead = markHead
        self.markSeq = markSeq
        self.newHead = newHead
        self.newSeq = newSeq
    }
}

/// The reply of `logMarks` and `acceptRestore`.
public struct LogMarksReply: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        /// The log holds every mark.
        case held
        /// The log is older than a mark, or was changed. Nothing is sealed until a person confirms.
        case refused
        /// The Keychain has not answered, or refused. Nothing is sealed.
        case unavailable
    }

    public var state: State
    /// Why nothing is sealed, or why the newest mark is not stored yet.
    public var reason: String?
    /// When the first mark was taken: from then on the marks guard the log.
    public var since: EpochMicroseconds?
    public var refused: [LogMarkRefusal]

    public init(
        state: State, reason: String? = nil, since: EpochMicroseconds? = nil,
        refused: [LogMarkRefusal] = []
    ) {
        self.state = state
        self.reason = reason
        self.since = since
        self.refused = refused
    }
}

/// The request of `acceptRestore`: exactly what the person was shown, and the external form of the
/// administrator's authorisation (`DeleteRunRequest.adminRight`).
public struct AcceptRestoreRequest: Codable, Sendable, Equatable {
    public var shown: [LogMarkRefusal]
    public var authorization: Data?

    public init(shown: [LogMarkRefusal], authorization: Data?) {
        self.shown = shown
        self.authorization = authorization
    }
}
