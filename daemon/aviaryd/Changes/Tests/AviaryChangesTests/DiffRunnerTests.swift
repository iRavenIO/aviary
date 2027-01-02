import AviaryKit
import AviaryStorage
import Foundation
import Testing

@testable import AviaryChanges

/// A hostile av-diff: the daemon bounds what it reads, kills on time, and refuses
/// anything but one complete, valid stream that ends with status 0.
@Suite struct DiffRunnerTests {
    private func run(
        _ f: DiffFixture, _ body: String, readInput: Bool = true,
        timeLimit: Duration = .seconds(20),
        maxOutput: Int? = nil
    ) throws -> Result<DiffTreeOutput, DiffFailure> {
        var helper = DiffHelper(
            unsandboxed: try f.fakeHelper(body, readInput: readInput), timeLimit: timeLimit)
        helper.maxOutputOverride = maxOutput
        do {
            return .success(try helper.treeNow(base: f.base, head: f.head, start: Wire.start()))
        } catch {
            return .failure(error)
        }
    }

    private func failure(_ r: Result<DiffTreeOutput, DiffFailure>) -> DiffFailure? {
        if case .failure(let e) = r { return e }
        return nil
    }

    @Test func validStreamIsRead() throws {
        let f = try DiffFixture()
        let r = try run(
            f, Wire.printf(Wire.added("a")) + "\n" + Wire.printf(Wire.summary(added: 1)))
        let out = try r.get()
        #expect(out.changes.map(\.path.storedKey) == ["a"])
    }

    @Test func endlessOutputIsCutAndTheHelperKilled() throws {
        let f = try DiffFixture()
        let body = """
            exec /usr/bin/awk 'BEGIN { while (1) printf "{\\"type\\":\\"change\\",\\"kind\\":\\"added\\",\\"path\\":\\"f%d\\",\\"headType\\":\\"file\\",\\"headHash\\":\\"\(Wire.hashA)\\",\\"headMode\\":420,\\"headSize\\":3}\\n", ++i }'
            """
        // A helper that is not cut ends with the time limit, which is another failure.
        let r = try run(f, body, maxOutput: 64 * 1024)
        #expect(failure(r)?.kind == .outputTooLarge)
    }

    @Test func endlessLineIsCutAtTheRecordLimit() throws {
        let f = try DiffFixture()
        let r = try run(f, "/bin/cat /dev/zero")
        #expect(failure(r)?.kind == .badRecord)
        #expect(failure(r)?.message.contains("record size limit") == true)
    }

    @Test func recordOverTheSizeLimitIsRefused() throws {
        let f = try DiffFixture()
        let big = String(repeating: "x", count: DiffLimits.maxRecordBytes)
        let r = try run(f, Wire.printf(Wire.added("a", ["reason": big])))
        #expect(failure(r)?.message.contains("record size limit") == true)
    }

    @Test func recordSplitAcrossReadsIsJoined() throws {
        let f = try DiffFixture()
        let line = Wire.added("split/name.txt")
        let half = line.index(line.startIndex, offsetBy: line.count / 2)
        let body = """
            /usr/bin/printf '%s' '\(line[..<half])'
            /bin/sleep 0.3
            /usr/bin/printf '%s\\n' '\(line[half...])'
            /bin/sleep 0.3
            \(Wire.printf(Wire.summary(added: 1)))
            """
        let out = try run(f, body).get()
        #expect(out.changes.map(\.path.storedKey) == ["split/name.txt"])
    }

    @Test func garbageAfterAValidStreamFails() throws {
        let f = try DiffFixture()
        let valid = Wire.printf(Wire.added("a")) + "\n" + Wire.printf(Wire.summary(added: 1))
        #expect(failure(try run(f, valid + "\n/usr/bin/printf 'garbage\\n'"))?.kind == .badRecord)
        let r = try run(f, valid + "\n/usr/bin/printf 'garbage'")
        #expect(failure(r)?.message.contains("ends inside a record") == true)
    }

    @Test func nonZeroExitAfterValidRecordsFails() throws {
        let f = try DiffFixture()
        let valid = Wire.printf(Wire.added("a")) + "\n" + Wire.printf(Wire.summary(added: 1))
        let r = try run(f, valid + "\nexit 1")
        #expect(failure(r)?.kind == .helperFailed)
    }

    @Test func silenceUntilTheTimeLimitKills() throws {
        let f = try DiffFixture()
        let started = ContinuousClock.now
        let r = try run(f, "exec /bin/sleep 600", readInput: false, timeLimit: .milliseconds(500))
        #expect(failure(r)?.kind == .timeout)
        #expect(ContinuousClock.now - started < .seconds(120))
    }

    @Test func helperThatClosesItsOutputAndStaysIsKilled() throws {
        let f = try DiffFixture()
        let body = Wire.printf(Wire.summary()) + "\nexec 1>&-\nexec /bin/sleep 60"
        let r = try run(f, body, timeLimit: .milliseconds(800))
        #expect(failure(r)?.kind == .timeout)
    }

    @Test func helperThatIgnoresAHugeStartMessageDoesNotBlock() throws {
        let f = try DiffFixture()
        var helper = DiffHelper(
            unsandboxed: try f.fakeHelper(Wire.printf(Wire.summary()), readInput: false),
            timeLimit: .seconds(10))
        helper.maxOutputOverride = nil
        var start = Wire.start()
        start.exclude += (0..<4000).map { DiffPattern(pattern: "p\($0)*", reason: "r\($0)") }
        let out = try helper.treeNow(base: f.base, head: f.head, start: start)
        #expect(out.changes.isEmpty)
    }

    @Test func limitRecordWithStatusThreeIsALimit() throws {
        let f = try DiffFixture()
        let r = try run(f, Wire.printf(#"{"type":"limit","limit":"time","max":120}"#) + "\nexit 3")
        #expect(failure(r)?.kind == .limit(name: "time", max: 120))
    }

    @Test func helperThatCannotStartFails() throws {
        let f = try DiffFixture()
        let helper = DiffHelper(unsandboxed: f.root + "/missing")
        #expect(throws: DiffFailure.self) {
            _ = try helper.treeNow(base: f.base, head: f.head, start: Wire.start())
        }
    }

    @Test func helperGetsAnEmptyEnvironmentAndNoExtraDescriptors() throws {
        let f = try DiffFixture()
        try f.write("open.txt", in: f.root, "x")
        let first = try FileHandle(forReadingFrom: URL(fileURLWithPath: f.root + "/open.txt"))
        defer { try? first.close() }
        // The shell holds its script at 10 or 255, so the number asked for is none of these.
        let open = fcntl(first.fileDescriptor, F_DUPFD, 100)
        try #require(open >= 100 && open != 255)
        defer { close(open) }
        // Fails the run (no summary) when a usual variable is set or a descriptor above 2 is open.
        let body = """
            [ -z "${HOME+x}${USER+x}${TMPDIR+x}" ] || exit 7
            if { true >&\(open); } 2>/dev/null; then exit 8; fi
            \(Wire.printf(Wire.summary()))
            """
        let out = try run(f, body).get()
        #expect(out.changes.isEmpty)
    }

    // MARK: File mode

    @Test func fileModeChecksHunks() throws {
        let f = try DiffFixture()
        let hunk =
            #"{"type":"hunk","baseStart":1,"baseLines":1,"headStart":1,"headLines":1,"lines":[{"op":"-","text":"a"},{"op":"+","text":"b"}]}"#
        let end = #"{"type":"end","binary":false,"truncated":false}"#
        let good = DiffHelper(
            unsandboxed: try f.fakeHelper(Wire.printf(hunk) + "\n" + Wire.printf(end)))
        let diff = try good.fileNow(base: f.base, head: f.head, path: "a.txt")
        #expect(diff.hunks.first?.lines.map(\.op) == [.removed, .added])
        let wrongCount = hunk.replacingOccurrences(of: #""headLines":1"#, with: #""headLines":5"#)
        let bad = DiffHelper(
            unsandboxed: try f.fakeHelper(Wire.printf(wrongCount) + "\n" + Wire.printf(end)))
        #expect(throws: DiffFailure.self) {
            _ = try bad.fileNow(base: f.base, head: f.head, path: "a.txt")
        }
        let badOp = hunk.replacingOccurrences(of: #""op":"+""#, with: #""op":"!""#)
        let bad2 = DiffHelper(
            unsandboxed: try f.fakeHelper(Wire.printf(badOp) + "\n" + Wire.printf(end)))
        #expect(throws: DiffFailure.self) {
            _ = try bad2.fileNow(base: f.base, head: f.head, path: "a.txt")
        }
    }

    @Test func fileModeRefusesABadPathBeforeStarting() throws {
        let f = try DiffFixture()
        let marker = f.root + "/started"
        let helper = DiffHelper(
            unsandboxed: try f.fakeHelper("/usr/bin/touch '\(marker)'", readInput: false))
        for path in ["../x", "/etc/hosts", ".git/config", "a/.GIT/x", "", "a\u{0}b"] {
            #expect(throws: DiffFailure.self) {
                _ = try helper.fileNow(base: f.base, head: f.head, path: path)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test func fileModeSilenceIsKilled() throws {
        let f = try DiffFixture()
        let helper = DiffHelper(
            unsandboxed: try f.fakeHelper("exec /bin/sleep 60", readInput: false),
            timeLimit: .milliseconds(500))
        #expect(
            throws: DiffFailure(
                .timeout, "av-diff did not finish within its time limit and was stopped.")
        ) {
            _ = try helper.fileNow(base: f.base, head: f.head, path: "a.txt")
        }
    }

    // MARK: Nothing written on failure

    @Test func badRecordWritesNothing() async throws {
        let f = try DiffFixture()
        let (database, runId) = try await f.database()
        let body = [
            Wire.added("good"), Wire.added(".git/hooks/post-checkout"), Wire.summary(added: 2),
        ]
        .map(Wire.printf).joined(separator: "\n")
        let helper = DiffHelper(unsandboxed: try f.fakeHelper(body))
        let builder = ChangeSetBuilder(exclusions: .init(), protected: .init())
        await #expect(throws: DiffFailure.self) {
            try await builder.make(
                helper: helper, base: f.base, head: f.head, database: database,
                changeSetId: "cs1", runId: runId, checkpointN: 1, incomplete: false, createdAt: 1)
        }
        let (sets, rows, status) = try await database.read { db in
            (
                try db.changeSets(runId: runId).count, try db.changeCount(changesetId: "cs1"),
                try db.run(id: runId)?.changeStatus
            )
        }
        #expect(sets == 0 && rows == 0)
        #expect(status != .pending)
        try await database.close()
    }
}
