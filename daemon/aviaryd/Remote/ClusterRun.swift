import AviaryKit
import Foundation

/// What this Mac keeps of a run on a cluster. The place has the run itself and its log.
public struct ClusterRun: Codable, Sendable, Equatable {
    public var id: String
    public var placeId: String
    /// The name that the person gave the place.
    public var placeName: String
    public var agentId: String
    public var projectId = ""
    public var projectRoot: String
    public var cwd: String
    public var title: String?
    public var pinned = false
    /// The separation that was asked for, and the one that the place gave.
    public var askedLevel: String
    public var level: String?
    /// The state in the words of the API.
    public var state = "preparing"
    public var createdAt: EpochMicroseconds
    public var startedAt: EpochMicroseconds?
    public var endedAt: EpochMicroseconds?
    public var exitStatus: Int?
    public var endReason: String?
    public var requestDigest: String
    public var terminal: Bool
    /// Since when every process of the run stands still because this Mac is away.
    public var standbySince: EpochMicroseconds?
    /// Every record up to this number was proved against the pinned keys.
    public var verified = 0
    /// Every record of an ended run is here.
    public var logComplete = false
    /// Why the log is not good, once the helper found that.
    public var logFault: String?
    /// What the run may ask this Mac for.
    public var channels: [String] = []
    public var folder: LiveFolder?
    /// Which sign-in pays, as words for the person.
    public var signIn: String?
    /// The settings that the run was asked for, one JSON object, with what was changed since. The place can hold it to less.
    public var settings = Data("{}".utf8)
    /// What the files of this Mac say about the run, for the review of its changes.
    public var config = Data("{}".utf8)
    /// Nil: no copy of the folder is here to compare with. False: the changed files are still to be fetched.
    public var changesTaken: Bool?

    public var isEnded: Bool { ["completed", "failed", "interrupted"].contains(state) }
    public var needsMac: Bool { channels.contains("model") || channels.contains("files") }

    /// The state in the words of a run on this Mac.
    public var runState: RunState {
        switch state {
        case "preparing", "waiting": .queued
        case "starting": .starting
        case "completed": .completed
        case "failed": .failed
        case "interrupted": .interrupted
        default: .running
        }
    }
}

/// The folder that a run has a live copy of, as the helper names it.
public struct LiveFolder: Codable, Sendable, Equatable {
    public var dir: String
    public var state: String
    public var exclude: [String]?

    public init(dir: String, state: String, exclude: [String]? = nil) {
        self.dir = dir
        self.state = state
        self.exclude = exclude
    }
}

/// How a live copy stands, as the helper tells it.
public struct LiveFolderStatus: Codable, Sendable, Equatable {
    public var files = 0
    public var took = 0
    public var gave = 0
    public var conflicts: [String]?
    public var runDeletes: [String]?
    public var macDeletes: [String]?
    public var left: [String: String]?
    public var done: Bool?
    public var waiting = 0
    public var stays = 0

    public init() {}

    enum CodingKeys: String, CodingKey {
        case files, took, gave, conflicts, left, done, waiting, stays
        case runDeletes = "run_deletes"
        case macDeletes = "mac_deletes"
    }
}

/// The run as the API gives it. Every text in it is one of the place.
struct RunAnswer: Decodable, Sendable {
    struct End: Decodable, Sendable {
        var reason: String?
        var exitStatus: Int?

        enum CodingKeys: String, CodingKey {
            case reason
            case exitStatus = "exit_status"
        }
    }
    struct Standby: Decodable, Sendable { var since: String }
    var id: String
    var state: String
    var level: String?
    var startedAt, endedAt: String?
    var end: End?
    var standby: Standby?

    static let states: Set<String> = [
        "preparing", "waiting", "starting", "running", "cut_off", "ending", "completed", "failed",
        "interrupted",
    ]
    static let levels: Set<String> = ["container", "sandbox", "vm"]

    /// Writes what is known into `run`. A word that this version does not know is left out.
    func into(_ run: inout ClusterRun) {
        guard id == run.id, Self.states.contains(state), !run.isEnded else { return }
        run.state = state
        if let level, Self.levels.contains(level) { run.level = level }
        run.startedAt = startedAt.flatMap(placeTime) ?? run.startedAt
        run.endedAt = endedAt.flatMap(placeTime) ?? run.endedAt
        run.exitStatus = end?.exitStatus.flatMap { (0...255).contains($0) ? $0 : nil }
        run.endReason = end?.reason.flatMap { word($0) }
        run.standbySince = state == "running" ? standby.flatMap { placeTime($0.since) } : nil
    }

    enum CodingKeys: String, CodingKey {
        case end, id, state, level, standby
        case startedAt = "started_at"
        case endedAt = "ended_at"
    }
}

/// A word of a closed list, or nothing: no other text of a place is taken for one.
func word(_ text: String) -> String? {
    (1...40).contains(text.utf8.count)
        && text.utf8.allSatisfy { (97...122).contains($0) || $0 == 95 } ? text : nil
}

func placeTime(_ text: String) -> EpochMicroseconds? {
    guard text.utf8.count == 24, text.hasSuffix("Z") else { return nil }
    let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    return (try? Date(text, strategy: style)).map(\.epochMicroseconds)
}

/// Where the runs of clusters are kept on this Mac, beside and never among the local runs.
public protocol ClusterRunStore: Sendable {
    func all() async throws(AviaryError) -> [ClusterRun]
    func save(_ run: ClusterRun) async throws(AviaryError)
    func remove(_ id: String) async throws(AviaryError)
    /// Keeps one record, with the bytes as the core has them. `number` is one more than the last.
    func append(run: String, number: Int, record: Data) async throws(AviaryError)
    /// The last record that was kept, and its hash.
    func last(run: String) async throws(AviaryError) -> (number: Int, head: String?)
}
