import AviaryTestSupport
import Foundation
import Testing

/// The part of `scripts/clean-reinstall.sh` that undoes
/// `aviary desktop enable`. The script as a whole stops apps and removes caches, so the test
/// runs only the lines between its two anchors, in bash, against a temporary HOME.
@Suite(.ownThreads) struct CleanReinstallDesktopSSHTests {
    let marked =
        "# BEGIN Aviary (added by aviary desktop enable)\nInclude ~/.aviary/ssh/config\n"
        + "# END Aviary\n"

    private func script() throws -> String {
        var url = URL(fileURLWithPath: #filePath)
        while url.path != "/",
            !FileManager.default.fileExists(
                atPath: url.appendingPathComponent("scripts/clean-reinstall.sh").path)
        {
            url.deleteLastPathComponent()
        }
        let text = try String(
            contentsOf: url.appendingPathComponent("scripts/clean-reinstall.sh"), encoding: .utf8)
        let start = try #require(text.range(of: "ssh_config=\"$HOME/.ssh/config\""))
        let end = try #require(text.range(of: "if [ \"$all\" = no ]; then\n  for path in"))
        return String(text[start.lowerBound..<end.lowerBound])
    }

    private func run(home: String, dry: String) throws -> String {
        let program =
            "say() { echo \"$@\"; }\ndry=\(dry)\nstamp=T\nconfig_real=\"$HOME/.aviary\"\n"
            + (try script())
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", program]
        process.environment = ["HOME": home, "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func makeHome() throws -> String {
        let path =
            FileManager.default.temporaryDirectory.path + "/aviary-reinstall-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: path + "/.ssh", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: path + "/.aviary/ssh", withIntermediateDirectories: true)
        return path
    }

    @Test func removesOnlyTheMarkedLinesAndOurFile() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let rest = "Host a\n  User x\n# END Aviary mine\nMatch all"
        try (marked + rest).write(toFile: home + "/.ssh/config", atomically: true, encoding: .utf8)
        try "x".write(toFile: home + "/.aviary/ssh/config", atomically: true, encoding: .utf8)
        _ = try run(home: home, dry: "no")
        #expect(try String(contentsOfFile: home + "/.ssh/config", encoding: .utf8) == rest)
        #expect(!FileManager.default.fileExists(atPath: home + "/.aviary/ssh/config"))
    }

    @Test func aDryRunChangesNothing() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try (marked + "Host a\n").write(
            toFile: home + "/.ssh/config", atomically: true, encoding: .utf8)
        try "x".write(toFile: home + "/.aviary/ssh/config", atomically: true, encoding: .utf8)
        let said = try run(home: home, dry: "yes")
        #expect(said.contains("would remove"))
        #expect(
            try String(contentsOfFile: home + "/.ssh/config", encoding: .utf8) == marked
                + "Host a\n")
        #expect(FileManager.default.fileExists(atPath: home + "/.aviary/ssh/config"))
    }

    /// Negative: lines that only look like a block are left alone.
    @Test func aMarkerThatIsNotAWholeBlockIsLeftAlone() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let broken = "# BEGIN Aviary (added by aviary desktop enable)\nHost mine\n# END Aviary\n"
        try broken.write(toFile: home + "/.ssh/config", atomically: true, encoding: .utf8)
        let said = try run(home: home, dry: "no")
        #expect(said.contains("not a whole block"))
        #expect(try String(contentsOfFile: home + "/.ssh/config", encoding: .utf8) == broken)
    }
}
