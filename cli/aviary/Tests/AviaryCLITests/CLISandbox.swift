import AviaryConfig
import AviaryKit
import Foundation
import Synchronization

@testable import aviary

/// What one run of the command gave.
struct CLIResult {
    let status: Int32
    let output: String
    let error: String
}

/// A temporary home folder holding a copy of the valid loader fixture as `~/.aviary`, with the
/// two project folders the fixture records. Every command runs in process against it, so no
/// test reads or writes the real `~/.aviary`.
struct CLISandbox {
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let fixtureFolder = repositoryRoot.appendingPathComponent(
        "tests/fixtures/config/loader")
    /// The home folder the fixtures were written for.
    static let fixtureHome = "/Users/test"

    static let webAppID = "web-app-91c2e0"
    static let apiID = "api-5b7e10"

    /// The sandbox folder.
    let folder: String

    var home: String { folder + "/home" }
    var root: String { home + "/.aviary" }
    var globalPath: String { root + "/config.yaml" }
    var webAppPath: String { root + "/projects/\(Self.webAppID)/config.yaml" }
    var apiPath: String { root + "/projects/\(Self.apiID)/config.yaml" }
    var webAppFolder: String { home + "/Projects/web-app" }
    var temporary: String { folder + "/tmp" }

    /// A new sandbox with the valid root.
    init() throws {
        folder =
            FileManager.default.temporaryDirectory.path + "/aviary-cli-tests-"
            + UUID().uuidString.lowercased()
        for path in [temporary, webAppFolder, home + "/Projects/api"] {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true)
        }
        try write(Self.fixture("valid/config.yaml"), to: globalPath)
        try write(Self.fixture("valid/projects/\(Self.webAppID)/config.yaml"), to: webAppPath)
        try write(Self.fixture("valid/projects/\(Self.apiID)/config.yaml"), to: apiPath)
    }

    /// Removes the sandbox.
    func remove() {
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// The text of the fixture `name` below `tests/fixtures/config/loader`.
    static func fixture(_ name: String) throws -> String {
        try String(contentsOf: fixtureFolder.appendingPathComponent(name), encoding: .utf8)
    }

    /// The `.expected` text of a fixture, without its final line break, with `~` meaning this
    /// sandbox's home.
    static func expected(_ name: String) throws -> String {
        var text = try fixture(name + ".expected")
        while text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    /// Writes `text` to `path`, its project paths moved into this sandbox's home.
    func write(_ text: String, to path: String) throws {
        let moved = text.replacingOccurrences(
            of: Self.fixtureHome + "/Projects/", with: home + "/Projects/")
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try moved.write(toFile: path, atomically: false, encoding: .utf8)
    }

    func read(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    /// Runs `aviary` with `arguments` in `currentDirectory` (the home folder by default).
    func run(
        _ arguments: [String], in currentDirectory: String? = nil,
        environment: [String: String] = [:], input: [String] = []
    ) async -> CLIResult {
        let captured = Captured(input: input)
        var env = ["PATH": "/usr/bin:/bin"]
        env.merge(environment) { _, new in new }
        let context = CLIContext(
            homeDirectory: home, currentDirectory: currentDirectory ?? home, environment: env,
            physicalMemory: 16 * 1024 * 1024 * 1024, temporaryDirectory: temporary,
            writeOutput: { text in captured.output.withLock { $0 += text } },
            writeError: { text in captured.error.withLock { $0 += text } },
            readLine: {
                captured.input.withLock { lines in lines.isEmpty ? nil : lines.removeFirst() }
            })
        let status = await AviaryCLI.run(arguments: arguments, context: context)
        return CLIResult(
            status: status, output: captured.output.withLock { $0 },
            error: captured.error.withLock { $0 })
    }

    /// A fake `$EDITOR`: each run copies the next of `texts` over the file it is given and
    /// counts its runs in `count`. Run number `failingRun` (counting from 1) changes nothing and
    /// exits with status 1, as `:cq` in vim does. Returns the environment that selects it.
    func fakeEditor(
        texts: [String], alsoChanging other: String? = nil, failingRun: Int? = nil
    ) throws -> [String: String] {
        let editorFolder = folder + "/editor"
        try FileManager.default.createDirectory(
            atPath: editorFolder, withIntermediateDirectories: true)
        for (index, text) in texts.enumerated() {
            try write(text, to: editorFolder + "/\(index + 1).yaml")
        }
        var script = """
            #!/bin/sh
            n=$(cat "$FAKE_EDITOR_FOLDER/count" 2>/dev/null || echo 0)
            n=$((n + 1))
            echo "$n" > "$FAKE_EDITOR_FOLDER/count"
            if [ "$n" = "$FAKE_EDITOR_FAILING_RUN" ]; then exit 1; fi
            cp "$FAKE_EDITOR_FOLDER/$n.yaml" "$1"

            """
        if let other {
            script += "echo '# changed elsewhere' >> '\(other)'\n"
        }
        let scriptPath = editorFolder + "/editor.sh"
        try script.write(toFile: scriptPath, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: scriptPath)
        return [
            "EDITOR": scriptPath, "FAKE_EDITOR_FOLDER": editorFolder,
            "FAKE_EDITOR_FAILING_RUN": failingRun.map(String.init) ?? "",
        ]
    }

    /// How many times the fake editor ran.
    func editorRuns() -> Int {
        let text = try? String(contentsOfFile: folder + "/editor/count", encoding: .utf8)
        return Int(text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
    }
}

/// The output and input of one run.
final class Captured: Sendable {
    let output = Mutex("")
    let error = Mutex("")
    let input: Mutex<[String]>

    init(input: [String]) {
        self.input = Mutex(input)
    }
}
