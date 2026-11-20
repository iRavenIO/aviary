import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

/// A stand-in for aviaryd: a shell script that records its arguments and answers as its
/// environment says. Named by `AVIARY_DAEMON`, as a Debug build allows.
struct StubDaemon {
    let box: DaemonSandbox
    let folder: String

    var script: String { folder + "/aviaryd-stub" }
    var argumentsFile: String { folder + "/arguments" }
    var goFile: String { folder + "/go" }

    init(_ box: DaemonSandbox, body: String) throws {
        self.box = box
        folder = box.sandbox.folder + "/stub"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let text = """
            #!/bin/sh
            for a in "$@"; do printf '%s\\n' "$a"; done > "\(argumentsFile)"
            \(body)

            """
        try text.write(toFile: script, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    }

    var environment: [String: String] { [ImageBuildCommand.daemonVariable: script] }

    func arguments() throws -> [String] {
        try String(contentsOfFile: argumentsFile, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    var ran: Bool { FileManager.default.fileExists(atPath: argumentsFile) }

    /// Runs `aviary image build` in the web-app project.
    func run(_ extra: [String] = [], environment: [String: String]? = nil) async -> CLIResult {
        await box.sandbox.run(
            ["image", "build"] + extra, in: box.sandbox.webAppFolder,
            environment: environment ?? self.environment)
    }
}

/// `aviary image build` (plan task 19), with a stub daemon script: arguments, log follow,
/// exit statuses. Nothing here starts a VM.
@Suite struct ImageBuildCommandTests {
    // MARK: Arguments

    @Test func startsTheDaemonWithTheProjectTheAgentAndAbsoluteDebugOptions() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let stub = try StubDaemon(box, body: "exit 0")
        let result = await stub.run([
            "--root", box.sandbox.root, "--data-root", "../../data", "--guest-binary",
            box.sandbox.folder + "/guest",
        ])
        #expect(result.status == ExitStatus.valid, "\(result.error)")
        #expect(
            try stub.arguments() == [
                "image", "build", "--project", box.sandbox.webAppFolder, "--agent", "claude-code",
                "--root", box.sandbox.root, "--data-root", box.sandbox.home + "/data",
                "--guest-binary", box.sandbox.folder + "/guest",
            ])
    }

    @Test func withoutDebugOptionsOnlyTheProjectAndAgentArePassed() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let stub = try StubDaemon(box, body: "exit 0")
        _ = await stub.run()
        #expect(
            try stub.arguments() == [
                "image", "build", "--project", box.sandbox.webAppFolder, "--agent", "claude-code",
            ])
    }

    @Test func anotherAgentIsRefusedWithoutStartingTheDaemon() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let stub = try StubDaemon(box, body: "exit 0")
        let result = await stub.run(["--agent", "codex"])
        #expect(result.status == ExitStatus.usage)
        #expect(result.error.contains("--agent \"codex\""))
        #expect(!stub.ran)
    }

    // MARK: Log follow

    @Test func theLogIsPassedOnWhileTheDaemonRuns() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        // The stub writes its second line only after the command has passed on the first, so
        // a command that waited for the end would make the stub give up and exit 3.
        let stub = try StubDaemon(
            box,
            body: """
                echo "line 1"
                echo "a message" >&2
                n=0
                while [ ! -f "$STUB_GO" ]; do
                  n=$((n + 1)); [ "$n" -gt 200 ] && exit 3
                  sleep 0.05
                done
                printf 'line 2\\nno break at the end'
                exit 0
                """)
        let output = Mutex("")
        let errors = Mutex("")
        let go = stub.goFile
        var environment = stub.environment
        environment["STUB_GO"] = go
        environment["PATH"] = "/usr/bin:/bin"
        let context = CLIContext(
            homeDirectory: box.sandbox.home, currentDirectory: box.sandbox.webAppFolder,
            environment: environment, physicalMemory: 16 << 30,
            temporaryDirectory: box.sandbox.temporary,
            writeOutput: { text in
                output.withLock { $0 += text }
                if text.contains("line 1") {
                    FileManager.default.createFile(atPath: go, contents: nil)
                }
            },
            writeError: { text in errors.withLock { $0 += text } },
            readLine: { nil })
        let status = await AviaryCLI.run(arguments: ["image", "build"], context: context)
        #expect(status == ExitStatus.valid, "\(errors.withLock { $0 })")
        #expect(output.withLock { $0 } == "line 1\nline 2\nno break at the end")
        #expect(errors.withLock { $0 } == "a message\n")
    }

    // MARK: Exit statuses

    @Test(arguments: [Int32(0), 64, 69, 70, 75, 78])
    func theDaemonsStatusIsPassedOn(status: Int32) async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let stub = try StubDaemon(box, body: "echo 'error: why' >&2\nexit \(status)")
        let result = await stub.run()
        #expect(result.status == status)
        #expect(result.error.contains("error: why"))
    }

    @Test(arguments: [Int32(1), 2, 65])
    func anyOtherStatusIsAnInternalError(status: Int32) async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let stub = try StubDaemon(box, body: "exit \(status)")
        let result = await stub.run()
        #expect(result.status == ExitStatus.failure)
        #expect(result.error.contains("unexpected status \(status)"))
    }

    @Test func aDaemonKilledByASignalMeansTheDaemonIsUnavailable() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let stub = try StubDaemon(box, body: "kill -9 $$")
        let result = await stub.run()
        #expect(result.status == ExitStatus.daemonUnavailable)
        #expect(result.error.contains("Aviary stopped"))
    }

    @Test func aDaemonThatCannotStartMeansTheDaemonIsUnavailable() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let stub = try StubDaemon(box, body: "exit 0")
        let result = await stub.run(
            environment: [ImageBuildCommand.daemonVariable: box.sandbox.folder + "/no-daemon"])
        #expect(result.status == ExitStatus.daemonUnavailable)
        #expect(result.error.contains("could not be started"))
    }

    @Test func outsideTheAppWithNoDaemonVariableTheDaemonIsNotFound() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let result = await box.sandbox.run(["image", "build"], in: box.sandbox.webAppFolder)
        #expect(result.status == ExitStatus.daemonUnavailable)
        #expect(result.error.contains("aviaryd) was not found"))
    }

    // MARK: Finding the daemon

    @Test func theDaemonIsFoundInTheAppBesideTheCommand() throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let contents = box.contents
        let helpers = contents.appendingPathComponent("Helpers")
        let macOS = contents.appendingPathComponent("MacOS")
        for url in [helpers, macOS] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let command = helpers.appendingPathComponent("aviary")
        let daemon = macOS.appendingPathComponent("aviaryd")
        FileManager.default.createFile(atPath: command.path, contents: Data())
        FileManager.default.createFile(atPath: daemon.path, contents: Data())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: daemon.path)
        // A link on the PATH is followed into the app.
        let link = URL(fileURLWithPath: box.sandbox.folder + "/aviary")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: command)

        let found = DaemonLocator.find(environment: [:], executable: link)
        #expect(found?.resolvingSymlinksInPath() == daemon.resolvingSymlinksInPath())
        #expect(
            DaemonLocator.find(
                environment: [ImageBuildCommand.daemonVariable: "/x/aviaryd"], executable: link)
                == URL(fileURLWithPath: "/x/aviaryd"))
        #expect(
            DaemonLocator.find(
                environment: [:], executable: URL(fileURLWithPath: "/usr/local/bin/aviary"))
                == nil)
    }

    // MARK: Signals

    @Test func aForwardedSignalReachesTheDaemon() async throws {
        let box = try DaemonSandbox()
        defer { box.remove() }
        let stub = try StubDaemon(
            box,
            body: """
                trap 'echo cancelled; exit 69' TERM
                echo started
                n=0
                while [ "$n" -lt 200 ]; do n=$((n + 1)); sleep 0.05; done
                exit 0
                """)
        let forwarder = SignalForwarder(installsHandlers: false)
        let output = Mutex("")
        let context = CLIContext(
            homeDirectory: box.sandbox.home, currentDirectory: box.sandbox.webAppFolder,
            environment: ["PATH": "/usr/bin:/bin"], physicalMemory: 16 << 30,
            temporaryDirectory: box.sandbox.temporary,
            writeOutput: { text in
                output.withLock { $0 += text }
                if text.contains("started") { forwarder.deliver(SIGTERM) }
            },
            writeError: { _ in }, readLine: { nil })
        let status = await DaemonProcess.run(
            URL(fileURLWithPath: stub.script), arguments: [], context: context,
            forwarder: forwarder)
        #expect(status == ExitStatus.imageNotBuilt)
        #expect(output.withLock { $0 } == "started\ncancelled\n")
    }

    // MARK: With the real aviaryd

    /// The command and the real aviaryd together, on a data folder with no base image: aviaryd
    /// recovers, refuses the build and the command exits 69 (spec 14.2).
    @Test func withTheRealDaemonAMissingBaseGives69() async throws {
        let aviaryd = try BuiltProducts.aviaryd()
        let box = try DaemonSandbox()
        defer { box.remove() }
        // aviaryd outside the app is told where the app's files are.
        let stub = try StubDaemon(
            box, body: "exec '\(aviaryd.path)' \"$@\" --app-contents '\(box.contents.path)'")
        let result = await stub.run(["--root", box.sandbox.root, "--data-root", box.dataRoot])
        #expect(result.status == ExitStatus.imageNotBuilt, "\(result.error)")
        #expect(result.error.contains(ImageStore.noBaseMessage))
        #expect(FileManager.default.fileExists(atPath: box.dataRoot + "/aviary.sqlite"))
    }
}
