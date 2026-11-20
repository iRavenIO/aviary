import AviaryKit
import AviaryStorage
import AviaryTelemetry
import Foundation
import Testing

@testable import AviaryImages

// The follow-ups of the M1 review fixes in the build driver: the exact wait for a step's last
// output (R22-4), the notices of the guest channels, and the refusal of a message over a limit.

private func builtReport(_ outcome: GoldenBuildOutcome) -> BuildReport? {
    if case .built(let report) = outcome { return report }
    Issue.record("Expected a build, got \(outcome)")
    return nil
}

/// Runs one build of `steps` and returns its report and log.
private func build(
    _ h: BuildHarness, _ steps: [(String, String)]
) async throws -> (BuildReport, String)? {
    let request = h.request(image: try BuildHarness.image(steps: steps))
    guard let report = builtReport(try await h.builder.build(request)) else { return nil }
    return (report, try h.logText(report.logBlob))
}

@Suite(.timeLimit(.minutes(1))) struct StepOutputTests {
    // MARK: R22-4, the step's last event

    /// The step's last line comes 700 ms after its `stepResult` on a connected, quiet events
    /// channel. The driver waits for the event the `stepResult` names, so the line is in the
    /// log. A wait for a quiet spell ended before it.
    @Test func aLastLineAfterAQuietSpellReachesTheLog() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(slowOutput: ["slow"]))
        let (report, log) = try #require(try await build(h, [("slow", "x")]))
        #expect(report.outcome == .built, "\(report.message ?? "")")
        #expect(log.contains("the last line of slow"), "\(log)")
        #expect(h.host.last?.reconnectCalls == 0)
        #expect(!log.contains("was lost"))
        await h.remove()
    }

    /// Output that does not come on the open events connection comes after the driver
    /// connects the events channel again.
    @Test func heldOutputComesAfterTheEventsChannelIsConnectedAgain() async throws {
        let h = try await BuildHarness(stepOutputWait: .milliseconds(200))
        h.host.set(GuestScript(heldOutput: ["held"]))
        let (report, log) = try #require(try await build(h, [("held", "x")]))
        #expect(report.outcome == .built, "\(report.message ?? "")")
        #expect(h.host.last?.reconnectCalls == 1)
        #expect(log.contains("Connecting the events channel again."), "\(log)")
        #expect(log.contains("the last line of held"), "\(log)")
        #expect(!log.contains("was lost"))
        await h.remove()
    }

    /// Output that never comes, also not after a reconnect, ends the wait after the bound. The
    /// log says up to which sequence the output was lost. The step itself passed.
    @Test func outputThatNeverComesIsLoggedAsLost() async throws {
        let h = try await BuildHarness(stepOutputWait: .milliseconds(200))
        h.host.set(GuestScript(lostOutput: ["mute"]))
        let started = ContinuousClock.now
        let (report, log) = try #require(try await build(h, [("mute", "x")]))
        #expect(report.outcome == .built, "\(report.message ?? "")")
        #expect(h.host.last?.reconnectCalls == 1)
        #expect(ContinuousClock.now - started < .seconds(10))
        let line = try #require(log.split(separator: "\n").first { $0.contains("was lost") })
        // The event the step's stepResult named.
        let named = try #require(h.host.last?.namedEvent(of: "mute"))
        #expect(line.contains("up to sequence \(named) was lost"), "\(line)")
        #expect(line.contains("also after the events channel was connected again"), "\(line)")
        await h.remove()
    }

    /// Events the guest's outbox dropped arrive as a gap before the named event. They count as
    /// received: the step ends as soon as the named event is in, with no reconnect, although
    /// the bound is a minute.
    @Test func eventsTheOutboxDroppedDoNotMakeTheHostWait() async throws {
        let h = try await BuildHarness(stepOutputWait: .seconds(60))
        h.host.set(GuestScript(droppedOutput: ["dropped"]))
        let started = ContinuousClock.now
        let (report, log) = try #require(try await build(h, [("dropped", "x")]))
        #expect(report.outcome == .built, "\(report.message ?? "")")
        #expect(ContinuousClock.now - started < .seconds(30))
        #expect(h.host.last?.reconnectCalls == 0)
        let named = try #require(h.host.last?.namedEvent(of: "dropped"))
        let gap = "Step output events \(named - 3) to \(named - 1) were lost."
        #expect(log.contains(gap), "\(log)")
        #expect(log.contains("the last line of dropped"), "\(log)")
        #expect(!log.contains("was lost:"))
        await h.remove()
    }

    // MARK: Notices

    /// An `answersLost` notice during a step fails the step at once with a clear reason, and
    /// the notice is a line in the build log. Without it the driver waited for the lost answer
    /// until the step's timeout.
    @Test func lostAnswersFailTheStep() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(answersLost: ["unlucky"]))
        let request = h.request(image: try BuildHarness.image(steps: [("unlucky", "x")]))
        let task = Task { try await h.builder.build(request) }
        let ended = await eventually {
            (try? await h.builds())?.contains { $0.state == .failed } == true
        }
        if !ended { task.cancel() }
        #expect(ended, "the step waited for the lost answer")
        let report = try #require(builtReport(try await task.value))
        #expect(report.outcome == .failed)
        #expect(report.failedStep == "unlucky")
        #expect(report.message?.contains("answers 3 to 4 never arrived") == true, "\(report)")
        let log = try h.logText(report.logBlob)
        #expect(log.contains("Answers 3 to 4 of the guest never arrived"), "\(log)")
        await h.remove()
    }

    /// Every notice becomes a line in the build log.
    @Test func everyNoticeHasALine() {
        let hello = GuestHello(
            protocolNumber: 1, guestVersion: "0.1.0", os: "Ubuntu", bootTime: 1, imageId: "",
            guestInstanceId: "first")
        var second = hello
        second.guestInstanceId = "second"
        #expect(
            GuestChannelNotice.guestRestarted(previous: hello, current: second).message
                .contains("instance first ended and second said hello"))
        #expect(
            GuestChannelNotice.streamCutShort(.events, "after 3 bytes").message
                .contains("port 1022 ended inside a frame (after 3 bytes)"))
        #expect(
            GuestChannelNotice.answersLost(7...7).message.hasPrefix(
                "Answer 7 of the guest never arrived"))
    }

    // MARK: Limits

    /// A step whose script is over the guest protocol's limit is refused with words that name
    /// the field and the limit, not as a guest that cannot be reached. Nothing is sent.
    @Test func aScriptOverTheLimitIsRefusedWithItsOwnWords() async throws {
        let h = try await BuildHarness()
        let script = String(repeating: "x", count: GuestLimits.scriptBytes + 1)
        let (report, _) = try #require(try await build(h, [("huge", script)]))
        #expect(report.outcome == .failed)
        #expect(report.failedStep == "huge")
        let message = try #require(report.message)
        #expect(!message.contains("could not be reached"), "\(message)")
        #expect(message.contains("The script of step"), "\(message)")
        #expect(message.contains("\(GuestLimits.scriptBytes) bytes"), "\(message)")
        #expect(h.host.last?.stepNames.contains("huge") == false)
        await h.remove()
    }

    /// The other fields over a limit name themselves too; a message within every limit is not
    /// refused.
    @Test func limitRefusalsNameTheFieldAndTheLimit() {
        let long = String(repeating: "v", count: GuestLimits.environmentValueBytes + 1)
        let value = BuildDriver.limitRefusal(
            .configureBuild(
                ConfigureBuild(buildId: "b", caCertificate: "", environment: ["A": long])))
        let valueText = value ?? ""
        #expect(valueText.contains("The value of the environment variable A"), "\(valueText)")
        #expect(value?.contains("\(GuestLimits.environmentValueBytes) bytes") == true)

        var many: [String: String] = [:]
        for index in 0...GuestLimits.environmentEntries { many["V\(index)"] = "x" }
        let entries = BuildDriver.limitRefusal(
            .configureBuild(ConfigureBuild(buildId: "b", caCertificate: "", environment: many)))
        #expect(entries?.contains("The build's environment") == true, "\(entries ?? "")")
        #expect(entries?.contains("limit of \(GuestLimits.environmentEntries) entries") == true)

        let name = BuildDriver.limitRefusal(
            .provisionStep(
                ProvisionStep(
                    index: 1, name: String(repeating: "n", count: GuestLimits.stepNameBytes + 1),
                    script: "true", timeoutMs: 1000)))
        #expect(name?.contains("The name of step 1") == true, "\(name ?? "")")

        let path = BuildDriver.limitRefusal(
            .cleanImage(CleanImage(projectPath: "/" + String(repeating: "p", count: 5000))))
        #expect(path?.contains("The project path") == true, "\(path ?? "")")

        let control = BuildDriver.limitRefusal(
            .provisionStep(ProvisionStep(index: 1, name: "a\nb", script: "true", timeoutMs: 1)))
        #expect(control?.contains("breaks a rule of the guest protocol") == true)

        #expect(
            BuildDriver.limitRefusal(
                .provisionStep(ProvisionStep(index: 1, name: "ok", script: "true", timeoutMs: 1)))
                == nil)
    }
}
