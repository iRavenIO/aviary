import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

extension EnvironmentValues {
    /// Whether Aviary's background service answers. While it is away, a page shows its normal
    /// empty state and no error line of its own: `ServiceNotice` speaks for every page.
    @Entry var serviceReachable = true
}

/// The one notice about Aviary's background service (owner's review of 6 December 2026), the
/// same on every page and in the menu bar panel. While the app starts or reaches the service
/// again it is one calm line with a spinner. Once the app has given up it is a card with plain
/// words, the reason (with the sentence about another installed copy) and "Try again".
/// While the service answers it shows nothing.
struct ServiceNotice: View {
    let model: AppModel

    static let startingText = "Starting Aviary's background service"
    static let gaveUpTitle = "Aviary's background service is not running"
    static let gaveUpHint = "Pages fill in again once it answers."
    static let retryTitle = "Try again"

    @State private var retrying = false

    var body: some View {
        switch model.service {
        case .starting, .building:
            HStack(spacing: Tokens.Spacing.s) {
                ProgressView().controlSize(.small)
                Text(Self.startingText)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Tokens.Spacing.contentPadding)
            .padding(.vertical, Tokens.Spacing.s)
            .accessibilityElement(children: .combine)
        case .unreachable(let reason):
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text(Self.gaveUpTitle)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                Text(reason + " " + Self.gaveUpHint)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .readableLine()
                Button(Self.retryTitle) {
                    retrying = true
                    Task {
                        await model.retryService()
                        retrying = false
                    }
                }
                .disabled(retrying)
            }
            .pageCard()
            .padding(.horizontal, Tokens.Spacing.contentPadding)
            .padding(.vertical, Tokens.Spacing.s)
        case .running:
            EmptyView()
        }
    }
}
