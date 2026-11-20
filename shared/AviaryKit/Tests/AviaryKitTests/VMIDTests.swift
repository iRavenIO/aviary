import Testing

@testable import AviaryKit

@Suite struct VMIDTests {
    @Test func numbersAreWrittenWithAtLeastThreeDigits() {
        #expect(VMID(number: 1)?.rawValue == "vm-001")
        #expect(VMID(number: 18)?.rawValue == "vm-018")
        #expect(VMID(number: 999)?.rawValue == "vm-999")
        #expect(VMID(number: 1000)?.rawValue == "vm-1000")
        #expect(VMID(number: 123_456)?.rawValue == "vm-123456")
    }

    @Test func zeroAndNegativeNumbersMakeNoId() {
        #expect(VMID(number: 0) == nil)
        #expect(VMID(number: -3) == nil)
    }

    @Test func numberReadsBackWhatWasMade() {
        for n in [1, 9, 10, 99, 100, 999, 1000, 54321] {
            #expect(VMID(number: n)?.number == n)
        }
    }

    @Test func malformedTextHasNoNumber() {
        for text in [
            "", "vm-", "vm-1", "vm-12", "vm-0000", "vm-01000", "vm--01", "vm-0x1", "VM-001",
            "x-001", "vm-000",
        ] {
            #expect(VMID(rawValue: text).number == nil, "\(text)")
        }
    }

    @Test func idsSortByNumber() {
        #expect(VMID(number: 999)! < VMID(number: 1000)!)
        #expect(VMID(number: 2)! < VMID(number: 10)!)
    }

    @Test func buildIdsAreBuildPlusUlid() {
        let id = BuildID(generator: ULIDGenerator())
        #expect(id.rawValue.hasPrefix("build_"))
        #expect(id.rawValue.count == 6 + 26)
        #expect(BuildID(rawValue: id.rawValue) == id)
        #expect(BuildID(rawValue: "build_nope") == nil)
        #expect(BuildID(rawValue: "run_" + id.ulid.string) == nil)
    }
}
