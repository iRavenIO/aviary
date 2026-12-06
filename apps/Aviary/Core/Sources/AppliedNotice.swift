import AviaryKit
import Foundation

/// What the Review window hands to the main window after it applied a change set in full (C64):
/// the run, its project, how many files were written and the apply Undo would reverse. The main
/// window shows it as a notice for a short while.
public struct AppliedNotice: Equatable, Sendable, Identifiable {
    public var runId: String
    /// The project's name, or nil when the window did not know it.
    public var project: String?
    public var count: Int
    /// The apply Undo would reverse, or nil when the daemon named none.
    public var applyId: String?

    public init(runId: String, project: String?, count: Int, applyId: String?) {
        self.runId = runId
        self.project = project
        self.count = count
        self.applyId = applyId
    }

    public var id: String { runId + "/" + (applyId ?? "") }

    /// "Applied 2 files to my-project.", or "Applied 2 files." with no project.
    public var text: String { Self.text(count: count, project: project) }

    /// The one sentence of an apply, shared by the window's headline and the notice.
    public static func text(count: Int, project: String?) -> String {
        let files = count == 1 ? "1 file" : "\(count) files"
        guard let project, !project.isEmpty else { return "Applied \(files)." }
        return "Applied \(files) to \(project)."
    }

    /// How long the main window shows the notice (C64).
    public static let shownSeconds: Double = 30
    /// How long the Review window waits before it closes after a full apply (C64).
    public static let closeDelaySeconds: Double = 1.5
}

/// Undo of one apply from outside the Review window: the notice of the main window and the row
/// of the Review page (C64).
public enum AppliedUndo {
    public static let failedSentence =
        "The undo did not finish. Open the review to see the state of the files."
    public static let unavailableSentence = "Aviary's background service is not available."

    /// Undoes the apply `applyId` of run `runId`. Nil when it was undone, else a sentence for
    /// the person.
    public static func run(
        client: (any ChangesClient)?, runId: String, applyId: String
    ) async -> String? {
        guard let client else { return unavailableSentence }
        do {
            let reply = try await client.undo(ApplyRef(runId: runId, applyId: applyId))
            return reply.status == .undone && !reply.undoPending ? nil : failedSentence
        } catch {
            return failedSentence
        }
    }
}
