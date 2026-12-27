import AppKit
import AviaryDesignSystem
import SwiftUI
import Testing

/// Draws a part of the design system on the window's ground to `.build/render/`.
@MainActor enum DesignLogRender {
    static func write(
        _ view: some View, name: String, scheme: ColorScheme, width: Double
    ) throws {
        let framed =
            view
            .frame(width: width, alignment: .topLeading)
            .padding(Tokens.Spacing.l)
            .background(Color.av.bgWindow)
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let folder = root.appendingPathComponent(".build/render", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(
            to: folder.appendingPathComponent(
                "designlog-\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }
}

/// The rows of the log, the table of requests and the detail of an event.
@MainActor @Suite struct DesignLogRowsRenderTests {
    private static func rows() -> some View {
        let long =
            "The total is rounded per item and then summed, so a cent goes missing on large orders"
        let rows: [TimelineRowContent] = [
            TimelineRowContent(
                id: 9, time: "10:41:12", badgeType: "ASSISTANT", badgeWord: "ASSISTANT",
                summary: long, trust: .agentReported, durationText: "5.2 s"),
            TimelineRowContent(
                id: 8, time: "10:41:05", badgeType: "PROCESS", badgeWord: "PROCESS",
                summary: "pytest tests/test_pay.py", trust: .guestReported, isIndented: true,
                durationText: "12 min 34 s"),
            TimelineRowContent(
                id: 7, time: "10:41:05", badgeType: "TOOL", badgeWord: "TOOL",
                summary: "Bash: pytest tests/test_pay.py", isRunning: true, trust: .agentReported,
                isIndented: true),
            TimelineRowContent(
                id: 6, time: "10:41:02", badgeType: "TOOL", badgeWord: "TOOL",
                summary: "Bash: npm install receipt-printer", isError: true,
                trust: .agentReported, isIndented: true, durationText: "4.8 s"),
            TimelineRowContent(
                id: 5, time: "10:41:01", badgeType: "BLOCKED", badgeWord: "BLOCKED",
                summary: "collect.example.net:443, not on the allowlist", isError: true),
            TimelineRowContent(
                id: 4, time: "10:40:49", badgeType: "NET", badgeWord: "NET",
                summary: "github.com/acme/receipt-printer", trust: .agentSentHostSeen,
                durationText: "0.4 s"),
            TimelineRowContent(
                id: 3, time: "10:40:40", badgeType: "FILE", badgeWord: "FILE",
                summary: "package.json changed, +1 -0", trust: .guestReportedWhileRoot),
            TimelineRowContent(
                id: 2, time: "10:40:22", badgeType: "CONTEXT", badgeWord: "CONTEXT",
                summary: "Note of the agent: 41% of the window is in use", trust: .agentReported,
                isQuiet: true),
            TimelineRowContent(
                id: 1, time: "10:40:20", badgeType: "APPLY", badgeWord: BadgeWords.checkpoint,
                summary: "Run started"),
        ]
        let repeated = TimeRail.repeatedTimes(rows.map { (id: $0.id, time: $0.time) })
        return FollowingList(newestId: 9, newCount: 0, onFollowing: { _ in }) {
            ForEach(rows) { row in
                if row.id == 9 { TurnDivider(turn: 2) }
                TimelineRow(content: row, showsTime: !repeated.contains(row.id))
            }
            OlderTurnLine()
        }
        .frame(height: 360)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func timeline(scheme: ColorScheme) throws {
        try DesignLogRender.write(Self.rows(), name: "rows-wide", scheme: scheme, width: 720)
        try DesignLogRender.write(Self.rows(), name: "rows-page", scheme: scheme, width: 490)
        try DesignLogRender.write(Self.rows(), name: "rows-narrow", scheme: scheme, width: 380)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func network(scheme: ColorScheme) throws {
        let table = NetworkTable(
            rows: [
                NetworkRowContent(
                    id: 4, time: "10:41:06", proto: "https", visibility: "Inspected",
                    method: "POST", host: "api.anthropic.com", path: "/v1/messages", status: "200",
                    sent: "12.4 KB", received: "4.0 KB", duration: "5.2 s", rule: "base"),
                NetworkRowContent(
                    id: 3, time: "10:41:01", proto: "https", host: "collect.example.net",
                    reason: "not on the allowlist", isBlocked: true, isError: true),
                NetworkRowContent(
                    id: 2, time: "10:40:49", proto: "https", visibility: "Inspected",
                    method: "GET", host: "registry.npmjs.org", path: "/receipt-printer",
                    status: "502", sent: "512 B", received: "1.2 MB", duration: "1.2 s",
                    rule: "allow-all", isError: true),
                NetworkRowContent(
                    id: 1, time: "10:40:49", proto: "tcp", visibility: "Metadata only",
                    host: "github.com", sent: "2 B", received: "310 KB", rule: "project",
                    isMetadataOnly: true),
            ], selection: .constant(3), hovered: 2, turnDividers: [4: 2]
        )
        .frame(height: 480)
        try DesignLogRender.write(table, name: "network-table", scheme: scheme, width: 940)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func detail(scheme: ColorScheme) throws {
        let json = """
            {
              "command": "swift test --filter Money",
              "timeout": 120000,
              "env": {
                "PATH": "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/Users/x/bin",
                "CI": true
              }
            }
            """
        func window(_ tab: String, _ blocks: [DetailBlock], title: String) -> some View {
            EventDetailWindow(
                title: title, position: "3 of 40",
                tabs: [
                    DetailWindowTab(
                        id: "Overview", title: "Overview", blocks: blocks, copyText: ""),
                    DetailWindowTab(id: "Request", title: "Request", blocks: blocks, copyText: ""),
                    DetailWindowTab(id: "Response", title: "Response", blocks: [], copyText: ""),
                ], initialTab: tab, onNext: {}, onClose: {}
            )
            .frame(width: 640, height: 440)
        }
        try DesignLogRender.write(
            window(
                "Request",
                [
                    .table(title: nil, rows: [KeyValueRow(key: "Method", value: "GET")]),
                    .json(title: "Body", text: json),
                ],
                title: "Net: GET registry.npmjs.org/@scope/a-package-with-a-very-long-name/-/x.tgz"),
            name: "detail-json", scheme: scheme, width: 640)
        try DesignLogRender.write(
            window("Overview", [.loading], title: "Bash"), name: "detail-loading", scheme: scheme,
            width: 640)
        try DesignLogRender.write(
            window(
                "Overview",
                [
                    .message(title: "Answer", "The body was not kept: it is larger than 1 MiB."),
                    .text(title: "Text", text: "14 passed in 0.62s"),
                ], title: "Bash"), name: "detail-message", scheme: scheme, width: 640)
    }

    /// Counts the rows a list makes.
    private final class Counter { var made = 0 }

    private struct Probe: View {
        let counter: Counter
        let id: Int
        var body: some View {
            counter.made += 1
            return TimelineRow(
                content: TimelineRowContent(
                    id: id, time: "10:41:12", badgeType: "TOOL", badgeWord: "TOOL",
                    summary: "Row \(id)"))
        }
    }

    /// A list of thousands makes only the rows near what is seen.
    @Test func thousandsOfRowsAreNotMade() {
        let counter = Counter()
        let list = FollowingList(
            newestId: 5000, newCount: 0, onFollowing: { _ in },
            content: { ForEach(0..<5000, id: \.self) { Probe(counter: counter, id: $0) } })
        let host = NSHostingView(rootView: list)
        host.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        let window = NSWindow(
            contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        #expect(counter.made > 0)
        #expect(counter.made < 500)
        window.contentView = nil
    }
}
