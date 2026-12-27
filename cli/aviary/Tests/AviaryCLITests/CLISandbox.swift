import AviaryConfig
import AviaryKit
import AviaryTestSupport
import Foundation
import Synchronization

@testable import aviary

/// What one run of the command gave.
struct CLIResult {
    let status: Int32
    let output: String
    let error: String
}

/// The sandbox of AviaryTestSupport: a temporary home with the valid loader fixture as
/// `~/.aviary`. Every command runs in process against it, so no test reads or writes the real
/// `~/.aviary`.
typealias CLISandbox = ConfigSandbox

extension ConfigSandbox {
    /// The environment of a test run: a fixed `PATH`, no administrator policy, then `extra`.
    /// No test reads the real policy file; a test that wants one sets
    /// `AVIARY_SYSTEM_POLICY` itself.
    static func environment(_ extra: [String: String]) -> [String: String] {
        var env = [
            "PATH": "/usr/bin:/bin", "AVIARY_SYSTEM_POLICY": "", "AVIARY_MANAGED": "",
        ]
        env.merge(extra) { _, new in new }
        return env
    }

    /// Runs `aviary` with `arguments` in `currentDirectory` (the home folder by default).
    func run(
        _ arguments: [String], in currentDirectory: String? = nil,
        environment: [String: String] = [:], input: [String] = []
    ) async -> CLIResult {
        let captured = Captured(input: input)
        let env = Self.environment(environment)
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
