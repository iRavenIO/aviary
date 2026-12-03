import AviaryKit
import Foundation
import Observation

/// The wording of the Changes tab of a run's page (M5 ruling E38).
public enum RunChangesTabText {
    public static let notAvailable = "Aviary's background service is not available."

    /// "Changes", or "Changes (2)" while two files wait for a decision.
    public static func title(toReview: Int) -> String {
        toReview > 0 ? "Changes (\(toReview))" : "Changes"
    }
}

/// The Changes tab of one run. It holds the same `ReviewModel` as the Review window, so the
/// change sets, the diff, Apply, Discard, Undo and the resume are the one piece of logic. The
/// model is made when the tab is first shown and reads the run again each time it is shown.
@MainActor @Observable
public final class RunChangesTabModel {
    public let runId: String
    public private(set) var review: ReviewModel?

    @ObservationIgnored private let client: (any ChangesClient)?
    @ObservationIgnored private let didChange: (@MainActor () -> Void)?

    /// - Parameter didChange: called after a decision, so the Runs list asks the daemon again.
    public init(
        runId: String, client: (any ChangesClient)?, didChange: (@MainActor () -> Void)? = nil
    ) {
        self.runId = runId
        self.client = client
        self.didChange = didChange
    }

    /// Why the tab has nothing to show, when it has no daemon to ask.
    public var unavailableText: String? { client == nil ? RunChangesTabText.notAvailable : nil }

    /// The tab is shown: make the model once, and read the run's change set.
    public func show() async {
        guard let client else { return }
        if review == nil {
            let made = ReviewModel(runId: runId, client: client)
            made.didChange = didChange
            review = made
        }
        await review?.load()
    }
}
