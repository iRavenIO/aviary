import AviaryDesignSystem
import SwiftUI
import Testing

/// Pictures of the states of a page: first use, loading, failed, no permission, offline, nothing
/// found, steps and results, in light and dark. They are looked at
/// by a person.
@MainActor @Suite struct DesignCardsStatesRenderTests {
    private func render<V: View>(
        _ view: V, _ name: String, _ scheme: ColorScheme, width: CGFloat, height: CGFloat
    ) throws {
        try ShellRenderTests.render(
            view
                .padding(Tokens.Spacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.av.bgWindow)
                // Time does not pass in a picture.
                .environment(\.avLoadingDelay, 0),
            name: "design-cards-\(name)", scheme: scheme, width: width, height: height)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func emptyAndProblems(scheme: ColorScheme) throws {
        try render(
            AdaptiveGrid(minWidth: 380) {
                EmptyStateView(
                    symbol: "shippingbox", title: "No base image",
                    message: "Build the base image once, then every run starts from it.",
                    actionTitle: "Build the base image"
                ) {}
                .pageCard()
                ProblemStateView(
                    .failed, title: "The runs could not be read",
                    message: "The background service did not answer in time.",
                    kept: "Nothing was lost: your runs go on.", actionTitle: "Try again"
                ) {}
                .pageCard()
                ProblemStateView(
                    .noPermission, title: "Aviary may not open this folder",
                    message: "Allow it under Privacy and Security in System Settings.",
                    actionTitle: "Open System Settings"
                ) {}
                .pageCard()
                ProblemStateView(
                    .offline, title: "The background service is not running",
                    message: "Aviary shows your runs when it is back.",
                    kept: "Your runs and their logs are kept.", actionTitle: "Start it"
                ) {}
                .pageCard()
                ProblemStateView.nothingFound("checkout") {}.pageCard()
                TabEmptyState(
                    symbol: "network", title: "No connections yet",
                    line: "Every request of the agent appears here.",
                    actionTitle: "Open the network rules"
                ) {}
                .pageCard()
            }, "states", scheme, width: 860, height: 860)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func loading(scheme: ColorScheme) throws {
        try render(
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                LoadingStateView(sentence: "Reading the numbers.", shape: .tiles(5))
                LoadingStateView(sentence: "Reading the runs.", shape: .rows(4)).pageCard()
                LoadingStateView(sentence: "Reading the diff.", shape: .text(lines: 5))
                    .pageCard()
            }, "loading", scheme, width: 860, height: 640)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func stepsAndResults(scheme: ColorScheme) throws {
        try render(
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                ProgressStepsView(
                    steps: ["Fetch", "Unpack", "Verify", "Install"], current: 2,
                    sentence: "Checking the image against its signature."
                )
                .pageCard()
                VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                    ResultLine(text: "The image is ready.", tone: .success)
                    ResultLine(text: "Nothing to change.", tone: .neutral)
                    ResultLine(
                        text: "The download stopped at 40 percent.", tone: .failure,
                        kept: "What was loaded is kept.", actionTitle: "Go on with the download"
                    ) {}
                }
                .pageCard()
                SectionCard("Project images") {
                    EmptyNote(
                        "Project images appear here after a run builds one.",
                        actionTitle: "New Run"
                    ) {}
                }
                SectionCard("Containers") { EmptyNote("No container runs.") }
            }, "results", scheme, width: 620, height: 560)
    }
}
