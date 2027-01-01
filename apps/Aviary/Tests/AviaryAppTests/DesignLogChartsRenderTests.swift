import AviaryAppCore
import AviaryDesignSystem
import SwiftUI
import Testing

/// The lanes, the map, the meters and the parts of the panel at the right of a
/// run.
@MainActor @Suite struct DesignLogChartsRenderTests {
    private static func lanes(selected: Bool) -> some View {
        let tool = SwimlaneItem.type(named: "TOOL")
        let items =
            SwimlaneItem.fixtures + [
                SwimlaneItem(id: 20, type: SwimlaneItem.type(named: "ALERT"), start: 500)
            ]
        return SwimlaneStrip(
            items: items, duration: 600, onSelect: { _ in },
            selection: selected ? 230...410 : nil, onDragSelect: { _ in },
            axisLabels: [
                SwimlaneAxisLabel(fraction: 0, text: "10:40:20"),
                SwimlaneAxisLabel(fraction: 0.33, text: "10:43:40"),
                SwimlaneAxisLabel(fraction: 0.66, text: "10:47:00"),
                SwimlaneAxisLabel(fraction: 1, text: "10:50:20"),
            ],
            extraLanes: [
                SwimlaneLaneSpec(
                    name: "Files", style: .files,
                    items: [
                        SwimlaneItem(id: 30, type: tool, start: 30),
                        SwimlaneItem(id: 31, type: tool, start: 120),
                        SwimlaneItem(id: 32, type: tool, start: 200, end: 240),
                        SwimlaneItem(id: 33, type: tool, start: 600),
                        // Too close to stand side by side: one mark with a number.
                        SwimlaneItem(id: 34, type: tool, start: 420),
                        SwimlaneItem(id: 35, type: tool, start: 422),
                        SwimlaneItem(id: 36, type: tool, start: 425),
                    ],
                    markStyles: [
                        30: SwimlaneMarkStyle(symbol: "eye", name: "Read"),
                        31: SwimlaneMarkStyle(symbol: "pencil", name: "Edit"),
                        33: SwimlaneMarkStyle(symbol: "xmark", name: "Delete"),
                        34: SwimlaneMarkStyle(symbol: "eye", name: "Read"),
                        35: SwimlaneMarkStyle(symbol: "eye", name: "Read"),
                        36: SwimlaneMarkStyle(symbol: "pencil", name: "Edit"),
                    ]),
                SwimlaneLaneSpec(
                    name: "Memory", style: .memory,
                    items: [SwimlaneItem(id: 40, type: tool, start: 300)]),
                SwimlaneLaneSpec(
                    name: "Browser", style: .memory,
                    items: [SwimlaneItem(id: 50, type: tool, start: 450)],
                    markStyles: [
                        50: SwimlaneMarkStyle(symbol: "macwindow", name: "Browser step")
                    ]),
            ],
            turnLines: [
                SwimlaneVLine(x: 0, label: "Turn 1"), SwimlaneVLine(x: 25, label: "Turn 2"),
                SwimlaneVLine(x: 260, label: "Turn 3"), SwimlaneVLine(x: 590, label: "Turn 4"),
            ],
            breaks: [SwimlaneVLine(x: 258, label: "idle 12m")], highlights: [180])
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func lanes(scheme: ColorScheme) throws {
        let both = VStack(spacing: Tokens.Spacing.l) {
            Self.lanes(selected: false)
            Self.lanes(selected: true)
        }
        try DesignLogRender.write(both, name: "lanes-wide", scheme: scheme, width: 720)
        try DesignLogRender.write(both, name: "lanes-narrow", scheme: scheme, width: 380)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func map(scheme: ColorScheme) throws {
        func dot(_ id: String, _ x: Double, _ y: Double, _ w: Double, _ blocked: Bool = false)
            -> WorldMapDot
        {
            WorldMapDot(
                id: id, longitude: x, latitude: y, weight: w, hasBlocked: blocked, label: id)
        }
        let map = WorldMapView(
            land: GeoDataLoader.land,
            dots: [
                dot("US", -98, 39, 1), dot("CA", -122, 37, 0), dot("DE", 10, 51, 0.4),
                dot("RU", 60, 56, 0, true), dot("JP", 138, 36, 0.6, true),
            ], selection: "DE"
        )
        .pageCard()
        try DesignLogRender.write(map, name: "map", scheme: scheme, width: 560)
    }

    private static func panel() -> some View {
        let path = "/Users/someone/Sites/Gitlab/someone/a-long-project-name/apps/checkout"
        return VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
            EnvironmentGroup(
                title: "Environment",
                rows: [
                    EnvironmentRow(key: "Machine", value: "This Mac", detail: "VM, default"),
                    EnvironmentRow(key: "Folder", value: "checkout", detail: path, help: path),
                    EnvironmentRow(
                        key: "Branch", value: "feature/round-the-total-once-and-not-per-item"),
                ])
            VStack(spacing: Tokens.Spacing.s) {
                SubagentPanelRow(
                    name: "Explore the receipt printer package", detail: nil, state: "Running",
                    symbol: Tokens.Icons.State.running.symbol, tint: Color.av.stateRunning,
                    effort: SessionTopEffort(level: 2, count: 5, word: "Medium"), model: "haiku")
                SubagentPanelRow(
                    name: "Review", detail: nil, state: "Done",
                    symbol: Tokens.Icons.State.done.symbol, tint: Color.av.stateCompleted,
                    effort: SessionTopEffort(level: nil, count: 5, word: "Default"),
                    model: "claude-sonnet-4-6-20260101")
            }
            SessionPanel(
                meter: ContextMeter(fraction: 0.41, detail: "82K of 200K tokens", percent: "41%"),
                agentRows: [KeyValueRow(key: "Calls", value: "212")],
                hostRows: [
                    KeyValueRow(key: "Duration", value: "12 min 34 s"),
                    KeyValueRow(key: "Folder", value: path),
                ], agentNote: "The numbers are the agent's own.")
            ContextMeter(
                segments: [
                    MeterSegment(
                        id: "s", name: "System prompt", value: 20, part: .rest, figure: "20K"),
                    MeterSegment(
                        id: "t", name: "Tool results", value: 40, part: .rest, figure: "40K"),
                    MeterSegment(id: "m", name: "Messages", value: 24, part: .rest, figure: "24K"),
                    MeterSegment(id: "u", name: "Tools", value: 4, part: .rest, figure: "4K"),
                    MeterSegment(id: "o", name: "Notes", value: 2, part: .rest, figure: "2K"),
                    MeterSegment(id: "f", name: "Free", value: 110, part: nil, figure: "110K"),
                ], limit: 200, detail: "90K of 200K tokens", percent: "45%")
            ContextMeter(fraction: nil, detail: nil, percent: nil)
            EffortBar(level: 3, count: 5)
            SessionSettingsPanel(
                rows: [
                    KeyValueRow(key: "Profile", value: "standard"),
                    KeyValueRow(key: "Network", value: "Allowlist"),
                    KeyValueRow(key: "Effort", value: "High"),
                ],
                notes: ["Network": "Fixed for this run"],
                pickers: [
                    "Effort": SettingsPicker(
                        options: [("h", "High")], selection: "h", onPick: { _ in })
                ],
                rules: [
                    SettingsRule(
                        ids: ["a"], title: "a-very-long-registry-host-name.example.org:443",
                        detail: "GET, HEAD", hasCredential: true, addedDuringRun: true,
                        removable: true)
                ],
                canChange: true, errorText: "The host was not allowed: the service did not answer.",
                hostInput: .constant(""),
                groups: [
                    SettingsGroup(title: "Run", summary: "standard", keys: ["Profile", "Effort"]),
                    SettingsGroup(
                        title: "Network", summary: "Allowlist, 1 host", keys: ["Network"],
                        holdsRules: true),
                    SettingsGroup(title: "Agent", summary: "Asks first", keys: []),
                ],
                openGroups: .constant(["Run", "Network"]))
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func panel(scheme: ColorScheme) throws {
        // What the panel gives its parts today, and a wider one.
        let inner = Tokens.Panel.width - Tokens.Spacing.m
        try DesignLogRender.write(Self.panel(), name: "panel", scheme: scheme, width: inner)
        try DesignLogRender.write(Self.panel(), name: "panel-wide", scheme: scheme, width: 380)
    }
}
