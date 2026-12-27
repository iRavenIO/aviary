import AviaryDesignSystem
import SwiftUI
import Testing

/// Pictures of the cards, rows, tiles, badges and the parts of the sidebar, in light and dark
/// They are looked at by a person.
@MainActor @Suite struct DesignCardsPartsRenderTests {
    private func render<V: View>(
        _ view: V, _ name: String, _ scheme: ColorScheme, width: CGFloat, height: CGFloat
    ) throws {
        try ShellRenderTests.render(
            view
                .padding(Tokens.Spacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.av.bgWindow),
            name: "design-cards-\(name)", scheme: scheme, width: width, height: height)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func cardsAndRows(scheme: ColorScheme) throws {
        try render(
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                PageTitleRow("Dashboard", subtitle: "1 run is active.") {
                    StateBadge(
                        "Running", tone: Color.av.stateRunning, symbol: "play.circle")
                    Button("New Run") {}.buttonStyle(.primaryPill)
                }
                SectionCard("Recent runs") {
                    VStack(spacing: Tokens.Spacing.xs) {
                        RowCard(
                            "Fix the checkout total", subtitle: "Completed", state: .completed,
                            selected: true
                        ) {
                            CardLink("Open") {}
                        }
                        RowCard("Release notes", subtitle: "Paused", state: .paused) {
                            ModelCostMark(factor: 2.5)
                        }
                        RowCard("One line, not chosen") { OriginBadge(.project) }
                        RowCard("One line, chosen", selected: true)
                    }
                } accessory: {
                    CardLink("Show all") {}
                }
                SectionCard("Base image") {
                    KeyValueTable(rows: [
                        KeyValueRow(key: "State", value: "Up to date, version 12"),
                        KeyValueRow(key: "Size", value: "6.8 GB"),
                        KeyValueRow(
                            key: "Folder",
                            value: "~/Library/Caches/Aviary/images/base/2026-12-24/pet-shop-v7",
                            monospaced: true),
                    ])
                }
                NoticeCard(
                    title: "A run has an open network",
                    message: "The agent can reach any public host. Its traffic is recorded.",
                    symbol: "exclamationmark.triangle", tone: Color.av.relaxed)
                NoticeCard(
                    title: "Aviary cannot reach its background service",
                    message: "Your runs go on. Try again, or open Settings.",
                    symbol: "xmark.octagon", tone: Color.av.degraded)
            }, "cards", scheme, width: 640, height: 900)
    }

    /// A page made of these parts, high enough to be drawn without its scroll view.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func imagesPage(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        try render(ImagesPage(model: model), "page-images", scheme, width: 960, height: 1500)
    }

    private static let tiles = [
        StatTileItem("Running", value: "0", symbol: "play") {},
        StatTileItem("On standby", value: "1", symbol: "pause") {},
        StatTileItem(
            "Changes to review", value: "2", detail: "In 1 run", note: "3 ended",
            symbol: "checkmark.circle"
        ) {},
        StatTileItem("Free disk", value: "2.5 GB", symbol: "internaldrive"),
        StatTileItem("Memory", value: "6.7 GB / 12 GB", symbol: "memorychip"),
        StatTileItem("Blocked", value: "1.11 GB", tone: Color.av.degraded),
    ]

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func tiles(scheme: ColorScheme) throws {
        try render(
            StatTileRow(Self.tiles), "tiles-wide", scheme, width: 1100, height: 180)
        try render(
            StatTileRow(Self.tiles), "tiles-narrow", scheme, width: 390, height: 440)
    }

    private struct Badges: View {
        var body: some View {
            VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
                HStack {
                    ForEach(RunState.allCases, id: \.self) {
                        StatusPill(state: $0)
                    }
                }
                HStack(spacing: Tokens.Spacing.m) {
                    ForEach(RunState.allCases, id: \.self) {
                        RunStateIcon($0)
                    }
                }
                HStack {
                    StateBadge("Connected", tone: Color.av.stateRunning, symbol: "checkmark")
                    StateBadge("Not set", tone: Color.av.textSecondary)
                    StateBadge("Old slot", tone: Color.av.degraded)
                    LegacyTag()
                }
                HStack {
                    ForEach(ConfigOrigin.allCases, id: \.self) { OriginBadge($0) }
                    ForEach([1, 2.5, 5, 10, 20], id: \.self) { ModelCostMark(factor: $0) }
                }
                HStack(alignment: .top, spacing: Tokens.Spacing.xl) {
                    VStack(spacing: Tokens.Spacing.xs) {
                        ForEach(Tokens.timelineTypes, id: \.word) { TypeBadge($0) }
                        TypeBadge(Tokens.timelineTypes[9], word: "CHECKPOINT")
                    }
                    VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                        ForEach(ImageStatus.allCases, id: \.self) {
                            ImageStatusBadge($0, version: "v4", progress: 0.4, inUse: 2)
                        }
                    }
                    .frame(width: 220)
                    VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                        ForEach(ChangeStatus.allCases, id: \.self) {
                            ChangeStatusChip($0, toReview: 3, applied: 12)
                        }
                    }
                }
            }
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func badges(scheme: ColorScheme) throws {
        try render(
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                Badges()
                Badges().pageCard()
            }, "badges", scheme, width: 860, height: 1160)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func runRowsAndCoverage(scheme: ColorScheme) throws {
        let counts = CoverageCounts(
            connections: 214, inspected: 198, metadataOnly: 14, blocked: 2, droppedIPv6Packets: 3)
        let rows = VStack(spacing: Tokens.Spacing.xs) {
            ForEach(RunRowModel.fixtures) {
                RunRow($0, selected: $0.id == "r1", showsMenu: false)
            }
        }
        for (name, width) in [("runs-wide", CGFloat(900)), ("runs-narrow", 460)] {
            try render(
                VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                    CoverageStrip(counts: counts, selected: .connections)
                    CoverageStrip(counts: counts, selected: .blocked)
                    rows
                    rows.pageCard()
                }, name, scheme, width: width, height: 760)
        }
    }

    private struct SidebarParts: View {
        @Namespace private var wide
        @Namespace private var rail
        private static let places: [(String, String, Int, String)] = [
            ("Dashboard", "square.grid.2x2", 0, ""),
            ("Runs", "play.circle", 2, "active"),
            ("Review", "checkmark.circle", 12, "to review"),
            ("Memory", "brain", 134, "to review"),
            ("Images", "shippingbox", 0, ""),
        ]
        var chosen = "Runs"

        var body: some View {
            HStack(alignment: .top, spacing: Tokens.Spacing.xl) {
                VStack(alignment: .leading, spacing: 0) {
                    SidebarGroupHeader("Work")
                    ForEach(Self.places, id: \.0) { place in
                        SidebarRow(
                            title: place.0, symbol: place.1,
                            selected: place.0 == chosen, badge: place.2, badgeWord: place.3,
                            namespace: wide
                        ) {}
                    }
                }
                .padding(Tokens.Spacing.s)
                .frame(width: Tokens.Sidebar.width)
                .background(Color.av.bgSidebar)
                VStack(spacing: Tokens.Spacing.xs) {
                    ForEach(Self.places, id: \.0) { place in
                        SidebarRailItem(
                            title: place.0, symbol: place.1,
                            selected: place.0 == chosen, badge: place.2, badgeWord: place.3,
                            namespace: rail
                        ) {}
                    }
                }
                .padding(.vertical, Tokens.Spacing.s)
                .frame(width: Tokens.RowHeight.sidebarRail)
                .background(Color.av.bgSidebar)
            }
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sidebarParts(scheme: ColorScheme) throws {
        try render(SidebarParts(), "sidebar", scheme, width: 360, height: 320)
    }

    /// Words one and a half times as long: nothing is cut in the title, the names and the steps.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func longWords(scheme: ColorScheme) throws {
        try render(
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                PageTitleRow(
                    "Container images of all projects",
                    subtitle: "Pulled once, kept on this Mac, and given to every run that asks."
                ) {
                    Button("Build the base image again") {}.buttonStyle(.primaryPill)
                }
                SectionCard("Everything that waits for a decision of yours") {
                    KeyValueTable(rows: [
                        KeyValueRow(
                            key: "Project images that a run built",
                            value: "Three, and one of them is out of date")
                    ])
                } accessory: {
                    CardLink("Show all of them") {}
                }
                ProgressStepsView(
                    steps: ["Fetch the image", "Unpack the archive", "Verify", "Install tools"],
                    current: 2, sentence: "Checking the image against its signature.")
            }, "long-words", scheme, width: 460, height: 460)
    }
}
