import AviaryKit
import Foundation
import Testing

@testable import AviaryImages

/// Retention of spec 8.6 and 13.12 (plan task 5): GI-13 at logic level.
@Suite struct RetentionTests {
    typealias F = ImageFixtures

    /// Five builds: versions 1 to 5, version 5 current, the rest superseded.
    static func fiveVersions() -> [Image] {
        (1...5).map { number in
            F.version(number, current: number == 5, state: number == 5 ? .ready : .superseded)
        }
    }

    // MARK: GI-13

    @Test func gi13KeepVersionsTwoAfterFiveBuildsWithOneOldVersionInUse() {
        let versions = Self.fiveVersions()
        let running = [F.vm(1, image: F.imageID(2))]
        let plan = Retention.goldenVersions(
            versions, inUse: ImageUse.versionsInUse(vms: running), keepVersions: 2)
        #expect(plan.keep == [F.imageID(2), F.imageID(4), F.imageID(5)])
        #expect(plan.delete == [F.imageID(1), F.imageID(3)])

        // The run ends: version 2 is no longer in use and goes too.
        let stopped = [F.vm(1, image: F.imageID(2), state: .stopped)]
        let after = Retention.goldenVersions(
            versions, inUse: ImageUse.versionsInUse(vms: stopped), keepVersions: 2)
        #expect(after.keep == [F.imageID(4), F.imageID(5)])
        #expect(after.delete == [F.imageID(1), F.imageID(2), F.imageID(3)])
    }

    @Test(arguments: [1, 2, 3, 5, 9])
    func keepVersionsKeepsTheCurrentAndTheNewestOthers(keepVersions: Int) {
        let plan = Retention.goldenVersions(
            Self.fiveVersions(), inUse: [], keepVersions: keepVersions)
        let kept = (max(1, 6 - keepVersions)...5).map(F.imageID)
        #expect(plan.keep == kept.sorted())
        #expect(Set(plan.keep).union(plan.delete).count == 5)
        #expect(Set(plan.keep).isDisjoint(with: plan.delete))
    }

    @Test func keepVersionsBelowOneStillKeepsTheCurrentVersion() {
        let plan = Retention.goldenVersions(Self.fiveVersions(), inUse: [], keepVersions: 0)
        #expect(plan.keep == [F.imageID(5)])
    }

    @Test func theCurrentVersionIsKeptWhenItIsNotTheNewest() {
        // 8.4 step 1 made version 2 current again; keepVersions 2 keeps it and version 5.
        var versions = Self.fiveVersions()
        versions[4].current = false
        versions[1].current = true
        let plan = Retention.goldenVersions(versions, inUse: [], keepVersions: 2)
        #expect(plan.keep == [F.imageID(2), F.imageID(5)])
    }

    @Test func aDeletingVersionIsDeletedUnlessInUse() {
        var versions = Self.fiveVersions()
        versions[3].state = .deleting
        let plan = Retention.goldenVersions(versions, inUse: [], keepVersions: 2)
        // Version 4 is on its way out, so version 3 is the previous Ready one.
        #expect(plan.keep == [F.imageID(3), F.imageID(5)])
        #expect(plan.delete.contains(F.imageID(4)))
        let used = Retention.goldenVersions(versions, inUse: [F.imageID(4)], keepVersions: 2)
        #expect(used.keep.contains(F.imageID(4)))
    }

    // MARK: A failed build never deletes a version

    @Test(arguments: [BuildState.failed, .cancelled, .interrupted])
    func aFailedBuildDeletesNothing(state: BuildState) {
        let build = F.build("6", state: state, endedAt: F.now)
        let plan = Retention.afterBuild(
            build, versions: Self.fiveVersions(), inUse: [], keepVersions: 2)
        #expect(plan == .nothing)
    }

    @Test func aSucceededBuildAppliesRetention() {
        let build = F.build("5", state: .succeeded, endedAt: F.now, imageID: F.imageID(5))
        let plan = Retention.afterBuild(
            build, versions: Self.fiveVersions(), inUse: [], keepVersions: 2)
        #expect(plan.delete == [F.imageID(1), F.imageID(2), F.imageID(3)])
    }

    // MARK: Base images

    @Test func aBaseIsKeptWhileACurrentGoldenImageOrARunningVMUsesIt() {
        let bases = [F.base(1), F.base(2), F.base(3), F.base(4, current: true)]
        let images = [
            // A current Golden Image on base 1.
            F.version(1, current: true, base: F.baseID(1)),
            // An older version on base 2: not current, so it keeps nothing.
            F.version(2, base: F.baseID(2)),
        ]
        // A build VM still runs from base 3.
        let vms = [
            F.vm(1, image: F.baseID(3), kind: .build),
            F.vm(2, image: F.baseID(2), state: .stopped),
        ]
        let plan = Retention.baseImages(bases, images: images, vms: vms)
        #expect(plan.keep == [F.baseID(1), F.baseID(3), F.baseID(4)])
        #expect(plan.delete == [F.baseID(2)])
    }

    @Test func aBaseNoLongerUsedIsDeleted() {
        let bases = [F.base(1), F.base(2, current: true)]
        let images = [F.version(1, current: true, base: F.baseID(2))]
        let plan = Retention.baseImages(bases, images: images, vms: [])
        #expect(plan.keep == [F.baseID(2)])
        #expect(plan.delete == [F.baseID(1)])
    }

    // MARK: Build logs

    @Test func failedBuildLogsAreKeptThirtyDays() {
        let builds = [
            F.build("1", state: .failed, endedAt: F.now - 30 * F.day),
            F.build("2", state: .failed, endedAt: F.now - 30 * F.day - 1),
            F.build("3", state: .cancelled, endedAt: F.now - 31 * F.day),
            F.build("4", state: .interrupted, endedAt: F.now - 40 * F.day),
            F.build("5", state: .failed, endedAt: F.now - 40 * F.day, logBlob: nil),
            F.build("6", state: .running),
        ]
        let release = Retention.buildLogsToRelease(builds, deletedImageIDs: [], now: F.now)
        #expect(release == ["build_2", "build_3", "build_4"])
    }

    @Test func aSucceededBuildLogGoesWithItsVersion() {
        let builds = [
            F.build("1", state: .succeeded, endedAt: F.now - 90 * F.day, imageID: F.imageID(1)),
            F.build("2", state: .succeeded, endedAt: F.now - 90 * F.day, imageID: F.imageID(2)),
        ]
        let release = Retention.buildLogsToRelease(
            builds, deletedImageIDs: [F.imageID(1)], now: F.now)
        #expect(release == ["build_1"])
    }
}
