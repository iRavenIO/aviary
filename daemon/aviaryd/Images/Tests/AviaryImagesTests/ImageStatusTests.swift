import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

/// Shared record builders for the status and retention tests.
enum ImageFixtures {
    static let day = ImageStatusReport.microsecondsPerDay
    /// A fixed "now": 1 November 2026, about.
    static let now: EpochMicroseconds = 1_793_500_000_000_000

    static func key(_ character: Character) -> String { String(repeating: character, count: 64) }

    static func imageID(_ version: Int) -> String {
        "img_01JD8X00000000000000000" + String(format: "%03d", version)
    }

    static func baseID(_ version: Int) -> String {
        "base_01JD8X00000000000000000" + String(format: "%03d", version)
    }

    static func version(
        _ number: Int, key: Character = "a", current: Bool = false,
        state: ImageState = .ready, builtAt: EpochMicroseconds? = now - day,
        base: String? = baseID(1)
    ) -> Image {
        Image(
            id: imageID(number), kind: .project, projectId: "demo", agentId: "claude-code",
            guest: .linux, version: number, imageKey: ImageFixtures.key(key),
            digest: ImageFixtures.key("d"), baseImageId: base, state: state, current: current,
            path: "images/project/\(imageID(number))", builtAt: builtAt,
            buildId: "build_\(number)")
    }

    static func base(_ number: Int, current: Bool = false, state: ImageState = .ready) -> Image {
        Image(
            id: baseID(number), kind: .base, baseDefinition: "ubuntu-24.04",
            agentId: "claude-code", guest: .linux, version: number, imageKey: key("b"),
            digest: key("e"), state: state, current: current,
            path: "images/base/\(baseID(number))", builtAt: now - day)
    }

    static func build(
        _ name: String, state: BuildState, key: Character? = "a",
        endedAt: EpochMicroseconds? = nil, failedStep: String? = nil, imageID: String? = nil,
        logBlob: String? = "blob"
    ) -> ImageBuild {
        ImageBuild(
            id: "build_" + name, kind: .project, projectId: "demo", agentId: "claude-code",
            trigger: .config, state: state, imageKey: key.map { ImageFixtures.key($0) },
            startedAt: (endedAt ?? now) - 60_000_000, endedAt: endedAt, failedStep: failedStep,
            logBlob: logBlob, imageId: imageID)
    }

    static func vm(
        _ number: Int, image: String, kind: VMKind = .run, state: VMState = .running
    ) -> VM {
        VM(
            id: VMID(number: number)!, kind: kind, imageId: AnyImageID(rawValue: image),
            guest: .linux, state: state, createdAt: now - 1_000_000)
    }
}

/// The status table of spec 8.6 and the v1 reading of `images.autoRebuild` (plan task 5, Q14).
@Suite struct ImageStatusTests {
    typealias F = ImageFixtures

    static func evaluate(
        versions: [Image] = [], builds: [ImageBuild] = [], key: Character = "a",
        maxAgeDays: Int = 14, vms: [VM] = []
    ) -> ImageStatusReport {
        ImageStatusReport.evaluate(
            versions: versions, builds: builds, currentKey: F.key(key), maxAgeDays: maxAgeDays,
            now: F.now, vms: vms)
    }

    // MARK: Every row of the 8.6 table

    @Test func readyWhenTheCurrentVersionMatchesTheKey() {
        let report = Self.evaluate(
            versions: [F.version(1), F.version(2, current: true)],
            builds: [F.build("2", state: .succeeded, endedAt: F.now - F.day)])
        #expect(report.status == .ready)
        #expect(report.status.label == "Ready")
        #expect(report.current?.id == F.imageID(2))
        #expect(report.outdatedReasons.isEmpty)
        #expect(report.run == .use(imageID: F.imageID(2), warning: nil))
    }

    @Test func buildingWithAPreviousVersionUsesItWithAWarning() {
        let report = Self.evaluate(
            versions: [F.version(1, current: true)],
            builds: [F.build("2", state: .running, key: "b")], key: "b")
        #expect(report.status == .building)
        #expect(report.activeBuild?.id == "build_2")
        #expect(report.run == .use(imageID: F.imageID(1), warning: .building))
        #expect(report.outdatedReasons == [.keyChanged])
    }

    @Test func buildingWithNoVersionWaits() {
        let report = Self.evaluate(builds: [F.build("1", state: .running)])
        #expect(report.status == .building)
        #expect(report.run == .waitForBuild)
    }

    @Test func aQueuedBuildCountsAsBuilding() {
        let report = Self.evaluate(
            versions: [F.version(1, current: true)], builds: [F.build("2", state: .queued)])
        #expect(report.status == .building)
    }

    @Test func buildFailedWithAPreviousVersionUsesItWithAWarning() {
        let report = Self.evaluate(
            versions: [F.version(1, current: true)],
            builds: [
                F.build("1", state: .succeeded, endedAt: F.now - 2 * F.day, imageID: F.imageID(1)),
                F.build("2", state: .failed, key: "b", endedAt: F.now - 60, failedStep: "2"),
            ], key: "b")
        #expect(report.status == .buildFailed)
        #expect(report.status.label == "Build failed")
        #expect(report.lastEndedBuild?.failedStep == "2")
        #expect(report.run == .use(imageID: F.imageID(1), warning: .buildFailed))
    }

    @Test func buildFailedWithNoVersionFailsTheRun() throws {
        let report = Self.evaluate(
            builds: [F.build("1", state: .failed, endedAt: F.now - 60, failedStep: "apt")])
        #expect(report.status == .buildFailed)
        guard case .fail(let message) = report.run else {
            Issue.record("Expected the run to fail, got \(report.run)")
            return
        }
        #expect(message.contains("build_1"))
        #expect(message.contains("\"apt\""))
        #expect(message.contains("aviary image build"))
    }

    @Test(arguments: [BuildState.cancelled, .interrupted])
    func cancelledAndInterruptedBuildsCountAsFailed(state: BuildState) {
        let report = Self.evaluate(
            versions: [F.version(1, current: true)],
            builds: [F.build("2", state: state, key: "b", endedAt: F.now - 60)], key: "b")
        #expect(report.status == .buildFailed)
    }

    @Test func outdatedWhenTheKeyChanged() {
        let report = Self.evaluate(versions: [F.version(1, current: true)], key: "b")
        #expect(report.status == .outdated)
        #expect(report.outdatedReasons == [.keyChanged])
        #expect(report.run == .use(imageID: F.imageID(1), warning: .outdated))
    }

    @Test func outdatedWhenPastTheAgeLimit() {
        let old = F.version(1, current: true, builtAt: F.now - 15 * F.day)
        let report = Self.evaluate(versions: [old])
        #expect(report.status == .outdated)
        #expect(report.outdatedReasons == [.pastAge])
        #expect(report.run == .use(imageID: F.imageID(1), warning: .outdated))
    }

    @Test func theAgeLimitIsStrict() {
        let exact = F.version(1, current: true, builtAt: F.now - 14 * F.day)
        #expect(Self.evaluate(versions: [exact]).status == .ready)
        let justOver = F.version(1, current: true, builtAt: F.now - 14 * F.day - 1)
        #expect(Self.evaluate(versions: [justOver]).status == .outdated)
        #expect(Self.evaluate(versions: [justOver], maxAgeDays: 15).status == .ready)
    }

    @Test func missingWhenNothingWasBuiltOrIsBuilding() {
        let report = Self.evaluate()
        #expect(report.status == .missing)
        #expect(report.current == nil)
        #expect(report.run == .startBuildAndWait)
    }

    @Test func aFailureForAnOlderKeyLeavesMissing() {
        let report = Self.evaluate(
            builds: [F.build("1", state: .failed, key: "a", endedAt: F.now - 60)], key: "b")
        #expect(report.status == .missing)
        #expect(report.run == .startBuildAndWait)
    }

    @Test func aFailureForAnOlderKeyIsNotBuildFailed() {
        // Version 1 has key a; a build for key b failed; the configuration went back to a.
        let report = Self.evaluate(
            versions: [F.version(1, current: true)],
            builds: [F.build("2", state: .failed, key: "b", endedAt: F.now - 60)], key: "a")
        #expect(report.status == .ready)
    }

    @Test func aSucceededBuildAfterAFailureClearsBuildFailed() {
        let report = Self.evaluate(
            versions: [F.version(1), F.version(2, current: true)],
            builds: [
                F.build("1", state: .failed, endedAt: F.now - 120),
                F.build("2", state: .succeeded, endedAt: F.now - 60, imageID: F.imageID(2)),
            ])
        #expect(report.status == .ready)
        #expect(report.lastEndedBuild?.id == "build_2")
    }

    @Test func aDeletingVersionIsNotCurrent() {
        let report = Self.evaluate(versions: [F.version(1, current: true, state: .deleting)])
        #expect(report.status == .missing)
    }

    @Test func eachVersionStatusIsExactlyOne() {
        // Building wins over Build failed and Outdated: the table lists Outdated as "no build
        // is running".
        let report = Self.evaluate(
            versions: [F.version(1, current: true, builtAt: F.now - 30 * F.day)],
            builds: [
                F.build("2", state: .failed, key: "b", endedAt: F.now - 120),
                F.build("3", state: .running, key: "b"),
            ], key: "b")
        #expect(report.status == .building)
        #expect(report.outdatedReasons == [.keyChanged, .pastAge])
    }

    // MARK: In use

    @Test func inUseCountsRunAndWarmVMsOfAnyVersionThatHaveNotStopped() {
        let versions = [F.version(1), F.version(2, current: true)]
        let vms = [
            F.vm(1, image: F.imageID(1)),
            F.vm(2, image: F.imageID(2), kind: .warm),
            F.vm(3, image: F.imageID(2), state: .stopping),
            F.vm(4, image: F.imageID(2), state: .booting),
            F.vm(5, image: F.imageID(2), state: .stopped),
            F.vm(6, image: F.baseID(1), kind: .build),
            F.vm(7, image: "img_01JD8X00000000000000000999"),
        ]
        #expect(Self.evaluate(versions: versions, vms: vms).inUse == 4)
    }

    // MARK: GI-12

    /// GI-12: Missing, Building, Ready, Building, Build failed, Outdated, with the In use count.
    @Test func gi12StatusSequence() {
        var versions: [Image] = []
        var builds: [ImageBuild] = []
        var seen: [ImageStatus] = []
        var counts: [Int] = []
        func look(_ key: Character, _ vms: [VM] = []) {
            let report = Self.evaluate(versions: versions, builds: builds, key: key, vms: vms)
            seen.append(report.status)
            counts.append(report.inUse)
        }

        // No image.
        look("a")
        // The first build runs.
        builds.append(F.build("1", state: .running, key: "a"))
        look("a")
        // It succeeds; a run boots from version 1.
        builds[0].state = .succeeded
        builds[0].endedAt = F.now - 600
        builds[0].imageId = F.imageID(1)
        versions.append(F.version(1, key: "a", current: true))
        let run = [F.vm(1, image: F.imageID(1))]
        look("a", run)
        // The image section changes: key b, a build runs.
        builds.append(F.build("2", state: .running, key: "b"))
        look("b", run)
        // That build fails at a step.
        builds[1].state = .failed
        builds[1].endedAt = F.now - 60
        builds[1].failedStep = "2"
        look("b", run)
        // A base update: key c, nothing building yet.
        look("c", run)

        #expect(seen == [.missing, .building, .ready, .building, .buildFailed, .outdated])
        #expect(counts == [0, 0, 1, 1, 1, 1])
    }

    // MARK: images.autoRebuild (Q14)

    @Test func autoRebuildOnRebuildsAChangedKeyAtNextUse() {
        let report = Self.evaluate(versions: [F.version(1, current: true)], key: "b")
        #expect(AutoRebuild.triggerAtNextUse(report, autoRebuild: true) == .config)
    }

    @Test func autoRebuildOffOnlyMarksAChangedKeyOutdated() {
        let report = Self.evaluate(versions: [F.version(1, current: true)], key: "b")
        #expect(report.status == .outdated)
        #expect(AutoRebuild.triggerAtNextUse(report, autoRebuild: false) == nil)
    }

    @Test func autoRebuildOnRebuildsAnImagePastMaxAgeDays() {
        let report = Self.evaluate(
            versions: [F.version(1, current: true, builtAt: F.now - 20 * F.day)])
        #expect(AutoRebuild.triggerAtNextUse(report, autoRebuild: true) == .age)
    }

    @Test func autoRebuildOffOnlyMarksAnImagePastMaxAgeDaysOutdated() {
        let report = Self.evaluate(
            versions: [F.version(1, current: true, builtAt: F.now - 20 * F.day)])
        #expect(report.status == .outdated)
        #expect(AutoRebuild.triggerAtNextUse(report, autoRebuild: false) == nil)
    }

    @Test func aNewBaseGivesTheBaseTrigger() {
        let report = Self.evaluate(versions: [F.version(1, current: true)], key: "b")
        #expect(
            AutoRebuild.triggerAtNextUse(
                report, autoRebuild: true, currentBaseImageID: F.baseID(2)) == .base)
        #expect(
            AutoRebuild.triggerAtNextUse(
                report, autoRebuild: true, currentBaseImageID: F.baseID(1)) == .config)
    }

    @Test(arguments: [true, false])
    func onlyMissingStartsABuildOtherwise(autoRebuild: Bool) {
        let missing = Self.evaluate()
        #expect(AutoRebuild.triggerAtNextUse(missing, autoRebuild: autoRebuild) == .config)
        let ready = Self.evaluate(versions: [F.version(1, current: true)])
        #expect(AutoRebuild.triggerAtNextUse(ready, autoRebuild: autoRebuild) == nil)
        let building = Self.evaluate(
            versions: [F.version(1, current: true)], builds: [F.build("2", state: .running)],
            key: "b")
        #expect(AutoRebuild.triggerAtNextUse(building, autoRebuild: autoRebuild) == nil)
        // No automatic retry after a failure (spec 8.4).
        let failed = Self.evaluate(
            versions: [F.version(1, current: true)],
            builds: [F.build("2", state: .failed, key: "b", endedAt: F.now - 60)], key: "b")
        #expect(failed.status == .buildFailed)
        #expect(AutoRebuild.triggerAtNextUse(failed, autoRebuild: autoRebuild) == nil)
    }

    // MARK: Settings

    @Test func settingsTakeTheSpecDefaults() {
        let defaults = ImageSettings(nil)
        #expect(defaults == ImageSettings(autoRebuild: true, maxAgeDays: 14, keepVersions: 2))
        let written = ImageSettings(
            ConfigGlobal.Images(autoRebuild: false, keepVersions: 3, maxAgeDays: 7))
        #expect(written == ImageSettings(autoRebuild: false, maxAgeDays: 7, keepVersions: 3))
    }
}
