import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Renders the Background tasks group at the top of the Session settings list,
/// closed, open and empty, and open with three tasks, and the window of
/// one task with its file list and with a file open, in both colour schemes, to `.build/render/`.
/// It checks only that each image is a non-empty PNG; looks are judged by a person.
@MainActor @Suite struct BackgroundTasksRenderTests {
    private static let rawRunId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private static func tool(
        _ id: Int, _ name: String, phase: String, key: String, _ summary: String,
        status: EventStatus = .ok
    ) -> Event {
        Event(
            runId: rawRunId, id: id, ts: ModelFixture.ago(Double(900 - id * 20)), kind: .tool,
            source: .hostGateway, trust: .agent, toolUseId: key, summary: summary,
            status: status,
            attrs: .object(["phase": .string(phase), "tool": .string(name)]))
    }

    private static func start(_ id: Int, key: String, _ command: String) -> Event {
        let input = String(
            decoding: try! JSONEncoder().encode(command), as: UTF8.self)
        return tool(
            id, "Bash", phase: "call", key: key,
            #"Bash {"command":\#(input),"run_in_background":true}"#)
    }

    static let events: [Event] = [
        tool(
            1, "Write", phase: "call", key: "w",
            #"Write {"file_path":"/work/train.py","content":"import time\nfor i in range(3):\n    print(i)\n    time.sleep(1)\n"}"#
        ),
        tool(2, "Write", phase: "result", key: "w", "Write File created"),
        start(3, key: "a", "python train.py --epochs 3 > out.log\n# second line"),
        tool(
            4, "Bash", phase: "result", key: "a",
            "Bash Command running in background with ID: bash_1"),
        start(5, key: "b", "npm run dev"),
        tool(
            6, "Bash", phase: "result", key: "b",
            "Bash Command running in background with ID: bash_2"),
        start(7, key: "c", "./scripts/watch.sh"),
        tool(8, "Bash", phase: "result", key: "c", "Bash permission denied", status: .error),
        tool(9, "BashOutput", phase: "call", key: "d", #"BashOutput {"bash_id":"bash_1"}"#),
        tool(
            10, "BashOutput", phase: "result", key: "d",
            "BashOutput <status>completed</status> <exit_code>0</exit_code> <stdout>0 1 2</stdout>"),
    ]

    private static func write(_ view: some View, name: String, scheme: ColorScheme) throws {
        let framed =
            view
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
        try FileManager.default.createDirectory(
            at: renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    /// The group as the first of the Session settings list: closed with no task, open with no
    /// task (one short line), and open with three tasks.
    private static func list(events: [Event], open: Bool) -> some View {
        let group = BackgroundTasksSection.group(
            runId: rawRunId.rawValue, events: events, runActive: true, loader: nil)
        return SessionSettingsPanel(
            rows: [], rules: [], canChange: false, hostInput: .constant(""),
            leadingGroup: group,
            openGroups: .constant(open ? [BackgroundTasksSection.groupTitle] : []))
    }

    @Test func groupSummary() {
        #expect(BackgroundTasksSection.summary(count: 0) == "None")
        #expect(BackgroundTasksSection.summary(count: 1) == "1")
        #expect(BackgroundTasksSection.summary(count: 3) == "3")
        let group = BackgroundTasksSection.group(
            runId: Self.rawRunId.rawValue, events: Self.events, runActive: true, loader: nil)
        #expect(group.title == "Background tasks")
        #expect(group.summary == "3")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sectionEmptyAndWithThreeTasks(scheme: ColorScheme) throws {
        let tasks = BackgroundTasks.tasks(from: Self.events, runActive: true)
        #expect(tasks.map(\.state) == [.ended, .running, .failed])
        let view = VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
            Self.list(events: [], open: false)
            Self.list(events: [], open: true)
            Self.list(events: Self.events, open: true)
        }
        .padding(Tokens.Spacing.l)
        .frame(width: Tokens.Panel.width, height: 420, alignment: .topLeading)
        try Self.write(view, name: "runs-background-tasks", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func detailSheet(scheme: ColorScheme) throws {
        let task = try #require(
            BackgroundTasks.tasks(from: Self.events, runActive: true).first)
        #expect(task.files.map(\.path) == ["train.py", "out.log"])
        #expect(task.files[0].content != nil && task.files[1].content == nil)
        let utc = TimeZone(identifier: "UTC")!
        try Self.write(
            RunPicture.dialog(
                BackgroundTaskDetail(item: task, timeZone: utc, onClose: {}),
                size: CGSize(width: 720, height: 640)),
            name: "runs-background-task-detail", scheme: scheme)
        try Self.write(
            RunPicture.dialog(
                BackgroundTaskDetail(
                    item: task, timeZone: utc, initialFile: "train.py", onClose: {}),
                size: CGSize(width: 720, height: 360)),
            name: "runs-background-task-file", scheme: scheme)
    }
}
