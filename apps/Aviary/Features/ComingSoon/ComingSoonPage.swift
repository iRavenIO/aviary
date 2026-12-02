import AviaryDesignSystem
import SwiftUI

/// A page of a feature the preview does not have yet (ruling S4): the title, the words
/// "Coming soon", what the feature will do, and what the preview does instead. It holds text
/// only: no button, field, toggle, list row or tab.
struct ComingSoonPage: View {
    let page: SidebarPage

    /// The words of one page.
    struct Content: Equatable {
        let will: String
        let instead: String
    }

    static func content(for page: SidebarPage) -> Content {
        switch page {
        case .review:
            return Content(
                will:
                    "Review shows the changes an agent made in a run, file by file. You choose which changes to apply to your project and which to leave out.",
                instead:
                    "In the preview, changes leave as an output folder. The Runs page shows the folder of each run."
            )
        case .timeline:
            return Content(
                will:
                    "Timeline lists what happened in a run, in order: each step of the agent, each command and each file it changed. You can follow a run as it goes and look back at it later.",
                instead: "In the preview, nothing is recorded.")
        case .gateway:
            return Content(
                will:
                    "The gateway sits between a run and the network. It applies the network rules of a project and adds credentials to requests, so keys stay outside the VM.",
                instead:
                    "In the preview, traffic goes through the base network stack. There is no proxy, no credential injection and no network policy."
            )
        default:
            return Content(will: "", instead: "")
        }
    }

    var body: some View {
        let content = Self.content(for: page)
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            PageHeader(title: page.title)
            Text("Coming soon")
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textSecondary)
            Text(content.will)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .frame(maxWidth: 560, alignment: .leading)
            Text("In this preview")
                .avStyle("section")
                .foregroundStyle(Color.av.textTertiary)
            Text(content.instead)
                .avStyle("body")
                .foregroundStyle(Color.av.textPrimary)
                .frame(maxWidth: 560, alignment: .leading)
            Spacer(minLength: 0)
        }
        .padding(Tokens.Spacing.contentPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
    }
}
