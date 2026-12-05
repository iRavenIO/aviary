import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 16: the Settings tab's calls, the start request's run-level fields, the image list's
/// `autoRebuild` and the notice of a changed Mac copy (rulings L2, L5, L7, L8, amendment C37).
final class XPCSettingsTests: XCTestCase {
    private func make(_ daemon: FakeDaemon) throws -> (DaemonListener, DaemonConnection) {
        let listener = try DaemonListener(target: .anonymous, policy: .debug()) { daemon }
        listener.resume()
        return (listener, DaemonConnection(endpoint: listener.endpoint, policy: .debug()))
    }

    func testSettingsCallsRoundTrip() async throws {
        let daemon = FakeDaemon()
        let (listener, connection) = try make(daemon)
        defer {
            connection.close()
            listener.invalidate()
        }
        let settings = try await connection.runSettings(RunSettingsRequest(runId: "run-1"))
        XCTAssertEqual(settings.runId, "run-1")
        XCTAssertEqual(
            settings.rows,
            [
                RunSettingRow(
                    key: "run.vm.cpus", value: "4", level: .project, savable: true,
                    projectValue: "6")
            ])
        let saved = try await connection.setProjectSetting(
            SetProjectSettingRequest(
                runId: "run-1", key: "run.filesystem.volumes", values: ["/Users/a/lib"]))
        XCTAssertEqual(saved.values, ["/Users/a/lib"])
        do {
            _ = try await connection.setProjectSetting(
                SetProjectSettingRequest(runId: "run-1", key: "run.network.allow", value: "x"))
            XCTFail("an unsavable key was saved")
        } catch {
            XCTAssertEqual((error as? AviaryError)?.code, .invalidState)
        }
    }

    func testImageListCarriesAutoRebuild() async throws {
        for flag in [true, false] {
            let daemon = FakeDaemon()
            daemon.autoRebuild = flag
            let (listener, connection) = try make(daemon)
            let list = try await connection.imageList()
            XCTAssertEqual(list.autoRebuild, flag)
            XCTAssertEqual(list.images.count, 1)
            // The older call still answers the images alone.
            let images = try await connection.listImages()
            XCTAssertEqual(images, list.images)
            connection.close()
            listener.invalidate()
        }
    }

    func testStartRequestRunLevelFieldsRoundTrip() throws {
        let request = StartRunRequest(
            agentId: "claude-code", projectRoot: "/tmp/p", workingFolder: "/tmp/p",
            columns: 80, rows: 24, environment: [:], arguments: [], stdin: .pipe,
            volumes: ["/Users/a/lib"], model: "opus", effort: "high")
        let data = try JSONEncoder().encode(request)
        XCTAssertEqual(try JSONDecoder().decode(StartRunRequest.self, from: data), request)
        // An older client's request has none of them.
        let old = StartRunRequest(
            agentId: "claude-code", projectRoot: "/tmp/p", workingFolder: "/tmp/p",
            columns: 80, rows: 24, environment: [:], arguments: [], stdin: .pipe)
        let decoded = try JSONDecoder().decode(
            StartRunRequest.self, from: try JSONEncoder().encode(old))
        XCTAssertNil(decoded.volumes)
        XCTAssertNil(decoded.model)
        XCTAssertNil(decoded.effort)
    }

    func testSettingTypesRoundTrip() throws {
        let reply = RunSettingsReply(
            runId: "r",
            rows: [
                RunSettingRow(
                    key: "run.filesystem.volumes", value: "/a, /b", values: ["/a", "/b"],
                    level: .run, savable: true, projectValues: ["/a"])
            ])
        XCTAssertEqual(
            try JSONDecoder().decode(
                RunSettingsReply.self, from: try JSONEncoder().encode(reply)), reply)
        XCTAssertEqual(
            RunSettingKey.allCases.map(\.rawValue),
            [
                "run.agent.model", "run.agent.effort", "run.agent.skipPermissions",
                "run.vm.profile", "run.vm.cpus", "run.vm.memory", "run.network.mode",
                "run.network.allow", "run.network.deny", "run.network.blockAddresses",
                "run.network.blockCountries", "run.network.tlsPassthrough",
                "run.filesystem.mode", "run.filesystem.volumes", "run.ports",
                "run.image.version", "run.context.size", "run.context.warnAt",
                "run.context.actAt", "run.context.atAct", "auto.context", "auto.memory",
                "auto.model", "auto.provider", "run.agent.mcp.allow", "run.agent.signIn",
                "run.agent.hookSet",
            ])
        XCTAssertEqual(
            RunSettingKey.savable.map(\.rawValue),
            [
                "run.agent.model", "run.agent.effort", "run.vm.profile", "run.vm.cpus",
                "run.vm.memory", "run.network.mode", "run.network.deny",
                "run.network.blockAddresses", "run.network.blockCountries",
                "run.network.tlsPassthrough", "run.filesystem.volumes", "run.ports",
                "run.context.size", "run.context.warnAt", "run.context.actAt",
                "run.context.atAct", "auto.context", "auto.memory", "auto.model",
                "auto.provider", "run.agent.mcp.allow", "run.agent.signIn", "run.agent.hookSet",
            ])
    }

    func testLimitsRefuseControlCharactersAndBadPaths() {
        for bad in ["a\nb", "a\rb", "a\u{0}b", "a\u{85}b", "a\u{2028}b", "a\u{FEFF}b", "a\tb"] {
            XCTAssertTrue(ProjectSettingLimits.hasControl(bad), bad.debugDescription)
        }
        XCTAssertFalse(ProjectSettingLimits.hasControl("opus [1m]: # \"'"))
        // Review L2: format characters that change how a path reads (bidi embeddings,
        // overrides, isolates and marks, zero-width space, word joiner, soft hyphen, tags).
        for scalar in [
            "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}", "\u{2066}", "\u{2067}",
            "\u{2068}", "\u{2069}", "\u{200E}", "\u{200F}", "\u{061C}", "\u{200B}", "\u{2060}",
            "\u{00AD}", "\u{E0001}",
        ] {
            let bad = "/Users/a/report" + scalar + "fdp.exe"
            XCTAssertTrue(ProjectSettingLimits.hasControl(bad), bad.debugDescription)
            XCTAssertFalse(ProjectSettingLimits.isVolumeForm(bad), bad.debugDescription)
        }
        // Ordinary names pass: accents, CJK, Persian letters with spaces, and the zero-width
        // non-joiner and joiner that Persian words and emoji need (decision in `hasControl`).
        for good in [
            "/Users/a/Café Été", "/Users/a/文档/项目", "/Users/a/پروژه های من",
            "/Users/a/می\u{200C}خواهم", "/Users/a/emoji 👩‍💻",
        ] {
            XCTAssertFalse(ProjectSettingLimits.hasControl(good), good.debugDescription)
            XCTAssertTrue(ProjectSettingLimits.isVolumeForm(good), good.debugDescription)
        }
        XCTAssertTrue(ProjectSettingLimits.isVolumeForm("/Users/a/lib"))
        for bad in ["/", "relative", "", "/a\nb", "/" + String(repeating: "a", count: 1024)] {
            XCTAssertFalse(ProjectSettingLimits.isVolumeForm(bad), bad)
        }
    }

    // MARK: The notice of a changed Mac copy (ruling L7)

    private let runId = "run_01JD0000000000000000000000"

    func testMacCopyChangeRoundTripsThroughItsEvent() throws {
        let changed = (0..<25).map {
            MacCopyChange.Path(folder: "/Users/a/web", path: "src/f\($0).swift")
        }
        let notice = MacCopyChange(runId: runId, changed: changed)
        XCTAssertEqual(notice.count, 25)
        XCTAssertEqual(notice.paths.count, MacCopyChange.maxPaths)
        guard RunID(rawValue: runId) != nil else {
            throw XCTSkip("the run id form changed")
        }
        let event = try XCTUnwrap(notice.event(at: 7))
        XCTAssertEqual(event.summary, "The Mac's copy changed after this run started: 25 files")
        let coded = try JSONDecoder().decode(Event.self, from: try JSONEncoder().encode(event))
        XCTAssertEqual(MacCopyChange(event: coded), notice)
        XCTAssertEqual(MacCopyChange.notices(in: [coded, coded]).count, 2)
    }

    /// Review L1 (security negative): a well-formed notice that the daemon did not write, for
    /// example a system event from `av-proxy`, is never shown as a notice.
    func testMacCopyChangeFromAnotherSourceOrTrustIsIgnored() throws {
        guard RunID(rawValue: runId) != nil else { throw XCTSkip("the run id form changed") }
        let good = MacCopyChange.Path(folder: "/Users/a/web", path: "src/a.swift")
        let event = try XCTUnwrap(
            MacCopyChange(runId: runId, count: 1, paths: [good]).event(at: 1))
        XCTAssertNotNil(MacCopyChange(event: event))
        for source in EventSource.allCases where source != .hostVM {
            var forged = event
            forged.source = source
            XCTAssertNil(MacCopyChange(event: forged), source.rawValue)
        }
        for trust in Trust.allCases where trust != .host {
            var forged = event
            forged.trust = trust
            XCTAssertNil(MacCopyChange(event: forged), trust.rawValue)
        }
        XCTAssertTrue(MacCopyChange.notices(in: [event]).count == 1)
    }

    func testMacCopyChangeRefusesWhatBreaksItsLimits() throws {
        guard RunID(rawValue: runId) != nil else { throw XCTSkip("the run id form changed") }
        let good = MacCopyChange.Path(folder: "/Users/a/web", path: "src/a.swift")
        XCTAssertNil(MacCopyChange(runId: runId, count: 1, paths: [good]).violation)
        let bad: [MacCopyChange] = [
            MacCopyChange(runId: "../x", count: 1, paths: [good]),
            MacCopyChange(runId: runId, count: 0, paths: [good]),
            MacCopyChange(runId: runId, count: MacCopyChange.maxCount + 1, paths: []),
            MacCopyChange(
                runId: runId, count: 21, paths: Array(repeating: good, count: 21)),
            MacCopyChange(
                runId: runId, count: 1,
                paths: [MacCopyChange.Path(folder: "/Users/a/web", path: "../etc/passwd")]),
            MacCopyChange(
                runId: runId, count: 1,
                paths: [MacCopyChange.Path(folder: "/Users/a/web", path: "/etc/passwd")]),
            MacCopyChange(
                runId: runId, count: 1,
                paths: [MacCopyChange.Path(folder: "relative", path: "a")]),
            MacCopyChange(
                runId: runId, count: 1,
                paths: [MacCopyChange.Path(folder: "/Users/a/web", path: "a\nb")]),
        ]
        for notice in bad {
            XCTAssertNotNil(notice.violation, "\(notice)")
            XCTAssertNil(notice.event(at: 1), "\(notice)")
        }
        // An event built by hand that breaks a limit does not decode as a notice.
        let id = try XCTUnwrap(RunID(rawValue: runId))
        let forged = Event(
            runId: id, id: 3, ts: 1, kind: .system, source: .hostVM, trust: .host,
            summary: "x", status: .ok,
            attrs: .object([
                "note": .string(MacCopyChange.note), "count": .int(1),
                "paths": .array([
                    .object(["folder": .string("/Users/a"), "path": .string("../../x")])
                ]),
            ]))
        XCTAssertNil(MacCopyChange(event: forged))
        var other = forged
        other.attrs = .object(["note": .string("rule-added")])
        XCTAssertNil(MacCopyChange(event: other))
    }
}
