import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Renders the Runs page in three states, in both colour schemes, to `.build/render/`. It
/// checks only that each image is a non-empty PNG; looks are judged by a person.
@MainActor @Suite struct RunsRenderTests {
    private func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, width: CGFloat = 1100
    ) throws {
        try RunPicture.write(
            view, name: name, scheme: scheme, size: CGSize(width: width, height: 640))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model()
        try render(
            RunsPage(model: model, now: { ModelFixture.now }, runListShown: .constant(true)),
            name: "runs-empty", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func list(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(runs: ModelFixture.sampleRuns)
        #expect(model.visibleRuns.count == 3)
        try render(
            RunsPage(model: model, now: { ModelFixture.now }, runListShown: .constant(true)),
            name: "runs-list", scheme: scheme)
    }

    /// The list after Delete of the selected run: the run is gone and the next
    /// one is open.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func listAfterDelete(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(runs: ModelFixture.sampleRuns)
        model.selectedRunID = "r-51b0d3f2"
        #expect(await model.delete(run: "r-51b0d3f2"))
        #expect(model.visibleRuns.map(\.id) == ["r-7c1e4a90", "r-0a9f77c3"])
        #expect(model.selectedRunID == "r-0a9f77c3")
        try render(
            RunsPage(model: model, now: { ModelFixture.now }, runListShown: .constant(true)),
            name: "runs-list-deleted",
            scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func selected(scheme: ColorScheme) async throws {
        let model = try await ModelFixture.model(runs: ModelFixture.sampleRuns)
        model.selectedRunID = "r-7c1e4a90"
        #expect(model.selectedRun != nil)
        try render(
            RunsPage(model: model, now: { ModelFixture.now }, runListShown: .constant(true)),
            name: "runs-selected",
            scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func pinned(scheme: ColorScheme) async throws {
        var runs = ModelFixture.sampleRuns
        runs[2].pinned = true
        runs[2].title = "Fix the flaky login test"
        let model = try await ModelFixture.model(runs: runs)
        let parts = RunListOrder.sections(model.visibleRuns, sort: .date, query: "")
        #expect(parts.pinned.map(\.id) == ["r-0a9f77c3"])
        let list = RunListColumn(
            runs: model.visibleRuns, openID: "r-7c1e4a90", now: ModelFixture.now,
            searchText: .constant(""), filter: .constant(.all),
            chip: { _ in RunChangeChip(status: .pending, toReview: 0, applied: 0) },
            duration: { _ in nil }, onSelect: { _ in }, onReview: { _ in }, onStop: { _ in },
            onNewRun: {}
        )
        .padding(Tokens.Spacing.l)
        try render(list, name: "runs-pinned", scheme: scheme, width: 320)
    }

    /// A run's real size: the size in the row caption, the Disk use and
    /// Cleaned up rows of the open run, an unmeasured run, and the Delete confirmation text.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func diskUse(scheme: ColorScheme) async throws {
        var runs = ModelFixture.sampleRuns
        runs[1].diskBytes = 12_000_000
        runs[1].diskApparentBytes = 4_724_464_025
        runs[1].diskMeasuredAt = 1
        runs[1].cleanedAt = 1
        // Two columns, so the whole disclosure fits: the rows and the Delete text, then the
        // open run's Info rows.
        let rows = HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                RunCompactRow(run: runs[1], now: ModelFixture.now, selected: true)
                RunCompactRow(run: runs[2], now: ModelFixture.now, selected: false)
                Text(DiskUseText.deleteMessage(bytes: runs[1].diskBytes))
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
            .frame(width: 320, alignment: .leading)
            RunDisclosure(
                run: runs[1], duration: "30 min 0 s",
                chip: RunChangeChip(status: .none, toReview: 0, applied: 0), onReview: {},
                onStop: {}
            )
            .frame(width: 320, alignment: .leading)
        }
        .padding()
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.av.bgWindow)
        #expect(DiskUseText.caption(runs[1]) == "12 MB")
        #expect(DiskUseText.caption(runs[2]) == nil)
        try render(rows, name: "runs-disk-use", scheme: scheme)
    }

    /// The Network tab's map: Preen's land and points on Aviary's outline, in its
    /// card, with an allowed place, a blocked place and a selected one. A still picture, so the
    /// points are drawn at full breath and with no rings.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func networkMap(scheme: ColorScheme) async throws {
        #expect(!GeoDataLoader.land.isEmpty)
        let dots = [
            WorldMapDot(
                id: "US", longitude: -98, latitude: 39, weight: 1, hasBlocked: false,
                label: "United States: 12 connections"),
            WorldMapDot(
                id: "DE", longitude: 10, latitude: 51, weight: 0.4, hasBlocked: false,
                label: "Germany: 4 connections"),
            WorldMapDot(
                id: "RU", longitude: 60, latitude: 56, weight: 0.1, hasBlocked: true,
                label: "Russia: 1 connection, 1 blocked"),
            WorldMapDot(
                id: "JP", longitude: 138, latitude: 36, weight: 0.2, hasBlocked: false,
                label: "Japan: 2 connections"),
        ]
        let map = VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            WorldMapView(land: GeoDataLoader.land, dots: dots, selection: "DE", live: true)
            Text(NetworkMapText.credit).avStyle("caption").foregroundStyle(Color.av.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pageCard()
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.av.bgWindow)
        .environment(\.avStaticLayout, true)
        try render(map, name: "network-map", scheme: scheme)
    }
}
