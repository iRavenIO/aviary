import AviaryKit
import os

/// The app's part of the system log (logging plan): every error sentence a page shows is also
/// one line, with the page's name, so a refusal the person saw can be found afterwards.
public enum AppLog {
    static let shown = AviaryLog.logger("app")

    static func showed(_ text: String?, on page: String) {
        guard let text else { return }
        shown.error("\(page, privacy: .public) shows: \(text, privacy: .public)")
    }

    /// An action the person took, or one the page skipped and why.
    static func action(_ text: String, on page: String) {
        shown.notice("\(page, privacy: .public): \(text, privacy: .public)")
    }
}
