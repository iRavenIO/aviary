import AviaryKit
import Foundation
import Observation

/// What the person decides about the live folder of a run on a cluster.
@MainActor @Observable
public final class RunFolderModel {
    public private(set) var isBusy = false
    public private(set) var errorText: String?
    /// What the last undo did, in one sentence.
    public private(set) var resultText: String?

    @ObservationIgnored private let client: (any PlacesClient)?
    private let runId: String

    public init(runId: String, client: (any PlacesClient)?) {
        self.runId = runId
        self.client = client
    }

    public var isOffered: Bool { client != nil }

    /// Takes one side for these paths. The list of the run changes with its next look at the folder.
    public func take(_ action: RunFolderRequest.Action, _ paths: [String]) async {
        guard action != .undo, !paths.isEmpty else { return }
        _ = await send(action, paths)
    }

    public func undo() async {
        guard let reply = await send(.undo, []) else { return }
        guard !reply.kept.isEmpty else {
            resultText = "Your folder is as it was before the run."
            return
        }
        let named = reply.kept.prefix(5).map { EventRows.safe($0, limit: 120) }
        let more = reply.kept.count > 5 ? " and \(reply.kept.count - 5) more" : ""
        resultText =
            "Your folder is as it was, but for what you changed later: "
            + named.joined(separator: ", ") + more + "."
    }

    private func send(
        _ action: RunFolderRequest.Action, _ paths: [String]
    ) async -> RunFolderReply? {
        guard let client, !isBusy else { return nil }
        isBusy = true
        defer { isBusy = false }
        do {
            let reply = try await client.runFolder(
                RunFolderRequest(runId: runId, action: action, paths: paths))
            errorText = nil
            return reply
        } catch {
            errorText = AppModel.describe(error)
            return nil
        }
    }
}
