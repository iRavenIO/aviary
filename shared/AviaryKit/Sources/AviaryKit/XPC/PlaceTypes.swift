import Foundation

// Runs on a cluster. A place is a cluster that the person added with a place file; the
// daemon keeps its key in the Keychain. Every text here that came from a place was made printable
// by the daemon, and is shown as text only.

/// How far a run is apart from others, as the run API names it.
public enum RunLevel: String, Codable, Sendable, Equatable, CaseIterable {
    case container, sandbox, vm
}

/// One cluster the person added.
public struct RunPlace: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    /// Where it is, for example `aviary.example.com:443`.
    public var address: String
    /// The runs of it that have not ended.
    public var openRuns: Int

    public init(id: String, name: String, address: String, openRuns: Int = 0) {
        self.id = id
        self.name = name
        self.address = address
        self.openRuns = openRuns
    }
}

/// `places(request:reply:)`: lists the places. With `add` it reads a place file first, with
/// `remove` it takes one out first; a place with open runs is not removed.
public struct PlacesRequest: Codable, Sendable, Equatable {
    public struct Add: Codable, Sendable, Equatable {
        /// The absolute path of the place file.
        public var path: String
        public var name: String

        public init(path: String, name: String) {
            self.path = path
            self.name = name
        }
    }
    public var add: Add?
    public var remove: String?

    public init(add: Add? = nil, remove: String? = nil) {
        self.add = add
        self.remove = remove
    }
}

public struct PlacesReply: Codable, Sendable, Equatable {
    public var places: [RunPlace]

    public init(places: [RunPlace]) { self.places = places }
}

/// The part of a start that is for a cluster. Without it a run is on this Mac.
public struct StartRunPlace: Codable, Sendable, Equatable {
    public var id: String
    /// Nil: a virtual machine of its own.
    public var level: RunLevel?
    /// The run works on the project folder itself, by way of a live copy, and not on a copy of it.
    public var liveFolder: Bool?
    /// The run may ask for the chosen SSH key of this Mac.
    public var sshKey: Bool?

    public init(
        id: String, level: RunLevel? = nil, liveFolder: Bool? = nil, sshKey: Bool? = nil
    ) {
        self.id = id
        self.level = level
        self.liveFolder = liveFolder
        self.sshKey = sshKey
    }
}

/// The state of the live copy of a folder. Of each list at most 200 paths are named.
public struct RunFolderState: Codable, Sendable, Equatable {
    public var path: String
    public var files: Int
    public var fromRun: Int
    public var toRun: Int
    /// Changed on both sides; each side keeps its own until the person chooses.
    public var conflicts: [String]
    /// Many deletions at once, which wait for the person.
    public var runDeletes: [String]
    public var macDeletes: [String]
    /// What stays on its side, and why.
    public var left: [String: String]
    /// Nothing is under way any more; the copy is done.
    public var done: Bool

    public init(
        path: String, files: Int = 0, fromRun: Int = 0, toRun: Int = 0, conflicts: [String] = [],
        runDeletes: [String] = [], macDeletes: [String] = [], left: [String: String] = [:],
        done: Bool = false
    ) {
        self.path = path
        self.files = files
        self.fromRun = fromRun
        self.toRun = toRun
        self.conflicts = conflicts
        self.runDeletes = runDeletes
        self.macDeletes = macDeletes
        self.left = left
        self.done = done
    }

    /// Something waits for the person.
    public var waits: Bool { !conflicts.isEmpty || !runDeletes.isEmpty || !macDeletes.isEmpty }
}

/// What a run on a cluster has beside what every run has.
public struct RunPlaceState: Codable, Sendable, Equatable {
    public var placeId: String
    public var name: String
    public var askedLevel: RunLevel
    /// The level the run got. Nil before it started.
    public var level: RunLevel?
    /// The run stands still since then, because it needs this Mac.
    public var standbySince: EpochMicroseconds?
    /// The cluster does not answer now, in one sentence.
    public var away: String?
    /// A sentence about the terminal, such as that its connection broke.
    public var terminal: String?
    /// Whether the connection for what the run asks this Mac stands. Nil: the run has none.
    public var line: Bool?
    /// The records up to this number were checked against the seal of the core.
    public var verifiedRecords: Int
    public var logComplete: Bool
    /// The log did not pass its check, in one sentence.
    public var logFault: String?
    public var folder: RunFolderState?
    /// The name of the sign-in that the run uses.
    public var signIn: String?
    /// The changed files are still on their way.
    public var changesPending: Bool

    public init(
        placeId: String, name: String, askedLevel: RunLevel, level: RunLevel? = nil,
        standbySince: EpochMicroseconds? = nil, away: String? = nil, terminal: String? = nil,
        line: Bool? = nil, verifiedRecords: Int = 0, logComplete: Bool = false,
        logFault: String? = nil, folder: RunFolderState? = nil, signIn: String? = nil,
        changesPending: Bool = false
    ) {
        self.placeId = placeId
        self.name = name
        self.askedLevel = askedLevel
        self.level = level
        self.standbySince = standbySince
        self.away = away
        self.terminal = terminal
        self.line = line
        self.verifiedRecords = verifiedRecords
        self.logComplete = logComplete
        self.logFault = logFault
        self.folder = folder
        self.signIn = signIn
        self.changesPending = changesPending
    }
}

/// `runFolder(request:reply:)`: decides what waits in the live copy of a run, or gives the folder
/// back as it was before the run changed it.
public struct RunFolderRequest: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable, Equatable {
        /// The version of this Mac wins.
        case takeMac
        /// The version of the run wins.
        case takeRun
        /// Only for a run that has ended.
        case undo
    }
    public var runId: String
    public var action: Action
    /// Relative to the folder. Empty: all that waits. Not for `undo`.
    public var paths: [String]

    public init(runId: String, action: Action, paths: [String] = []) {
        self.runId = runId
        self.action = action
        self.paths = paths
    }
}

public struct RunFolderReply: Codable, Sendable, Equatable {
    /// What `undo` left alone, since the person changed it later.
    public var kept: [String]

    public init(kept: [String] = []) { self.kept = kept }
}
