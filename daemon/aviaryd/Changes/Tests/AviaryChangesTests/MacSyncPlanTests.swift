import Testing

@testable import AviaryChanges

struct MacSyncPlanTests {
    typealias Entry = MacCopyCompare.Entry
    private let old = Entry.file(size: 3, seconds: 100, nanoseconds: 0)
    private let new = Entry.file(size: 5, seconds: 200, nanoseconds: 0)
    private let other = Entry.file(size: 4, seconds: 300, nanoseconds: 0)

    private func step(
        _ mac: Entry, _ base: Entry, _ work: Entry, same: Bool = false,
        _ path: MacSyncPlan.Guard = .init()
    ) -> MacSyncStep {
        MacSyncPlan.step(mac: mac, base: base, work: work, sameMacWork: same, guard: path)
    }

    @Test func aSameMacIsNothingWhateverTheWorkspaceHolds() {
        #expect(step(old, old, old) == .same)
        #expect(step(old, old, other) == .same)
        #expect(step(.absent, .absent, new) == .same)
    }

    @Test func aChangedFileWithAnUntouchedWorkspaceIsBroughtIn() {
        #expect(step(new, old, old) == .bringIn)
    }

    @Test func aNewFileWithNothingInTheWorkspaceIsBroughtIn() {
        #expect(step(new, .absent, .absent) == .bringIn)
    }

    @Test func aDeletedFileWithAnUntouchedWorkspaceIsBroughtIn() {
        #expect(step(.absent, old, old) == .bringIn)
    }

    @Test func aChangeThatTheWorkspaceAlreadyHasIsAdopted() {
        #expect(step(new, old, new, same: true) == .adopt)
        #expect(step(new, .absent, new, same: true) == .adopt)
        #expect(step(.absent, old, .absent, same: true) == .adopt)
    }

    @Test func aChangeOnBothSidesIsAConflict() {
        #expect(step(new, old, other) == .conflict)
        #expect(step(new, .absent, other) == .conflict)
        #expect(step(.absent, old, other) == .conflict)
        #expect(step(new, old, .absent) == .conflict)
    }

    @Test func aFolderFollowsTheSameRows() {
        #expect(step(.folder, .folder, .folder) == .same)
        #expect(step(.folder, .absent, .absent) == .bringIn)
        #expect(step(.absent, .folder, .folder) == .bringIn)
        #expect(step(.folder, .absent, .folder, same: true) == .adopt)
        #expect(step(.folder, .absent, new) == .conflict)
    }

    @Test func aFurtherFolderHasTheWorkspaceEqualToTheBaseline() {
        // The caller passes work: base, so a change is always brought in.
        #expect(step(new, old, old) == .bringIn)
        #expect(step(.absent, old, old) == .bringIn)
    }

    @Test func aLinkIsSkippedOnAnySide() {
        let link = Entry.link("target")
        #expect(step(link, .absent, .absent) == .skip(.link))
        #expect(step(.link("b"), .link("a"), .link("a")) == .skip(.link))
        #expect(step(new, old, link) == .skip(.link))
        #expect(step(.absent, link, link) == .skip(.link))
        #expect(step(link, link, link) == .same)
    }

    @Test func aFileOver64MiBIsSkipped() {
        let limit = MacSyncPlan.maxFileBytes
        let big = Entry.file(size: limit + 1, seconds: 9, nanoseconds: 0)
        let edge = Entry.file(size: limit, seconds: 9, nanoseconds: 0)
        #expect(step(big, old, old) == .skip(.tooLarge))
        #expect(step(new, big, big) == .skip(.tooLarge))
        #expect(step(new, old, big) == .skip(.tooLarge))
        #expect(step(edge, old, old) == .bringIn)
    }

    @Test func theGuardsSkipBeforeAnythingElse() {
        #expect(step(new, old, old, .init(active: false)) == .skip(.notActive))
        #expect(step(new, old, old, .init(isGit: true)) == .skip(.git))
        #expect(step(new, old, old, .init(isVMLocal: true)) == .skip(.vmLocal))
        #expect(step(new, old, old, .init(isExcluded: true)) == .skip(.excluded))
        #expect(step(.absent, old, old, .init(isSpecial: true)) == .skip(.special))
        #expect(step(old, old, old, .init(isGit: true)) == .skip(.git))
    }
}
