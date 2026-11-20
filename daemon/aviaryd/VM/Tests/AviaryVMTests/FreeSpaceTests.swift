import AviaryKit
import Foundation
import Testing

@testable import AviaryVM

@Suite struct FreeSpaceTests {
    private let gb = FreeSpace.gigabyte

    @Test func thresholdsAreTheOnesOfAdr0007() {
        #expect(FreeSpace.buildMinimumBytes == 13 * gb)
        #expect(FreeSpace.runMinimumBytes == 5 * gb)
        #expect(FreeSpace.pauseBelowBytes == 2 * gb)
    }

    @Test func buildIsRefusedJustBelowThirteenGB() {
        #expect(throws: AviaryError.self) { try FreeSpace.checkBuild(freeBytes: 13 * gb - 1) }
        #expect(throws: AviaryError.self) { try FreeSpace.checkBuild(freeBytes: 0) }
    }

    @Test func buildStartsAtExactlyThirteenGBAndAbove() throws {
        try FreeSpace.checkBuild(freeBytes: 13 * gb)
        try FreeSpace.checkBuild(freeBytes: 500 * gb)
    }

    @Test func runIsRefusedJustBelowFiveGB() {
        #expect(throws: AviaryError.self) { try FreeSpace.checkRun(freeBytes: 5 * gb - 1) }
    }

    @Test func runStartsAtExactlyFiveGBAndAbove() throws {
        try FreeSpace.checkRun(freeBytes: 5 * gb)
        try FreeSpace.checkRun(freeBytes: 6 * gb)
    }

    @Test func aRunMayStartWhereABuildMayNot() throws {
        try FreeSpace.checkRun(freeBytes: 10 * gb)
        #expect(throws: AviaryError.self) { try FreeSpace.checkBuild(freeBytes: 10 * gb) }
    }

    @Test func pauseHappensJustBelowTwoGBOnly() {
        #expect(FreeSpace.shouldPause(freeBytes: 2 * gb - 1))
        #expect(FreeSpace.shouldPause(freeBytes: 0))
        #expect(!FreeSpace.shouldPause(freeBytes: 2 * gb))
        #expect(!FreeSpace.shouldPause(freeBytes: 3 * gb))
    }

    @Test func everyRefusalHasTheCapacityCodeAndSaysWhatToDelete() {
        let build = captured { try FreeSpace.checkBuild(freeBytes: 12 * gb) }
        let run = captured { try FreeSpace.checkRun(freeBytes: 4 * gb) }
        for error in [build, run] {
            #expect(error?.code == .capacity)
            #expect(error?.message.contains(FreeSpace.whatToDelete) == true)
        }
        #expect(FreeSpace.pauseMessage(freeBytes: gb).contains(FreeSpace.whatToDelete))
    }

    @Test func messagesNameTheNeededAndTheFreeAmount() {
        let error = captured { try FreeSpace.checkBuild(freeBytes: 12 * gb) }
        #expect(error?.message.contains("13.0 GB") == true)
        #expect(error?.message.contains("12.0 GB") == true)
    }

    @Test func freeBytesOfARealFolderIsPositive() throws {
        let free = try FreeSpace.freeBytes(at: FileManager.default.temporaryDirectory)
        #expect(free > 0)
    }

    @Test func freeBytesOfAMissingFolderFails() {
        let missing = URL(fileURLWithPath: "/nonexistent-aviary-\(UUID().uuidString)")
        #expect(throws: AviaryError.self) { try FreeSpace.freeBytes(at: missing) }
    }

    private func captured(_ body: () throws -> Void) -> AviaryError? {
        do {
            try body()
            return nil
        } catch {
            return error as? AviaryError
        }
    }
}
