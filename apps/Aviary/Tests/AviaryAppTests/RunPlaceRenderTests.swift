import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Runs on a cluster: the New Run sheet, the page of a run, the choice of files and the settings.
@MainActor @Suite(.serialized) struct RunPlaceRenderTests {
    private final class Places: PlacesClient {
        func places(_ request: PlacesRequest) async throws -> PlacesReply {
            PlacesReply(places: [
                RunPlace(id: "one", name: "Team", address: "team.example.com:443", openRuns: 1),
                RunPlace(id: "two", name: "Office", address: "office.example.com:443"),
            ])
        }
        func runFolder(_ request: RunFolderRequest) async throws -> RunFolderReply {
            RunFolderReply(kept: [])
        }
    }

    private static let folder = RunFolderState(
        path: "/p/shop", files: 120, fromRun: 4, toRun: 120,
        conflicts: ["src/checkout/total.ts", ".vscode/tasks.json"], runDeletes: ["docs/old.md"])

    private static func run(_ state: AviaryKit.RunState = .running) -> RunSummary {
        var run = ModelFixture.sampleRuns[0]
        run.state = state
        if state == .completed {
            run.resumeRefusal = "A run on a cluster cannot be resumed from this Mac yet."
        }
        run.place = RunPlaceState(
            placeId: "one", name: "Team", askedLevel: .vm, level: .sandbox,
            standbySince: state == .running ? ModelFixture.sampleRuns[0].startedAt : nil,
            folder: folder, signIn: "ChatGPT subscription")
        return run
    }

    private static func draw(
        _ view: some View, _ name: String, _ scheme: ColorScheme, _ size: CGSize
    ) async throws {
        let window = DesignFrameRenderTests.window(
            view.background(Color.av.bgWindow), size: size, scheme: scheme)
        try await DesignFrameRenderTests.settle(window, milliseconds: 500)
        try DesignRunsRenderTests.picture(window, "place-\(name)", scheme)
        window.contentView = nil
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func newRun(scheme: ColorScheme) async throws {
        let places = PlacesModel(client: Places())
        await places.load()
        for cluster in [false, true] {
            var choice = NewRunChoice(folder: "/p/shop", agentId: "codex")
            choice.placeId = cluster ? "one" : nil
            choice.liveFolder = cluster ? true : nil
            choice.placeSSHKey = cluster ? true : nil
            let sheet = NewRunSheet(
                agents: [NewRunAgent(id: "codex", title: "Codex", effortLevels: ["low", "high"])],
                choice: choice, moreShown: false, onStart: { _ in }, onCancel: {}, places: places,
                signInNote: { _ in "ChatGPT subscription pays. It stays on this Mac." })
            try await Self.draw(
                sheet, cluster ? "new-run" : "new-run-mac", scheme,
                CGSize(width: NewRunSheet.width, height: 900))
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func page(scheme: ColorScheme) async throws {
        for (name, state) in [("page", AviaryKit.RunState.running), ("page-ended", .completed)] {
            let page = RunTracePage(
                run: Self.run(state), now: ModelFixture.now, showsPanel: false, timeline: nil,
                network: nil, feed: nil, tab: .constant(.terminal),
                terminalPreview: DesignRunsRenderTests.output, places: Places())
            try await Self.draw(
                page.padding(Tokens.Spacing.l), name, scheme, CGSize(width: 820, height: 620))
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func choiceAndSettings(scheme: ColorScheme) async throws {
        let model = RunFolderModel(runId: "run_1", client: Places())
        try await Self.draw(
            RunFolderChoice(state: Self.folder, model: model, onClose: {}), "files", scheme,
            CGSize(width: RunFolderChoice.width, height: 420))
        try await Self.draw(
            PlacesSection(model: PlacesModel(client: Places())).padding(Tokens.Spacing.l),
            "settings", scheme, CGSize(width: 720, height: 300))
    }
}
