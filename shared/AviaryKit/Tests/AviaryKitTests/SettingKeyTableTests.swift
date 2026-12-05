import Testing

@testable import AviaryKit

@Suite("SettingKeyTable")
struct SettingKeyTableTests {
    @Test func everyKeyHasATitle() {
        for key in RunSettingKey.allCases {
            #expect(!key.info.title.isEmpty, "\(key.rawValue)")
        }
    }

    @Test func everySavableKeyAcceptsText() {
        for key in RunSettingKey.savable {
            #expect(!key.info.accepts.isEmpty, "\(key.rawValue)")
        }
    }

    @Test func titlesAreUniqueInAGroup() {
        for group in RunSettingGroupName.allCases {
            let titles = RunSettingKey.allCases.filter { $0.info.group == group }.map(\.info.title)
            #expect(Set(titles).count == titles.count, "\(group)")
        }
    }

    @Test func listKindIsExactlyTheListKeys() {
        for key in RunSettingKey.allCases {
            #expect(
                (key.info.kind == .list) == RunSettingKey.lists.contains(key), "\(key.rawValue)")
        }
    }

    @Test func contextKeysNameTheirBounds() {
        typealias L = ProjectSettingLimits
        let size = RunSettingKey.contextSize.info.accepts
        #expect(size.contains("\(L.contextSizeRange.lowerBound)"))
        #expect(size.contains("\(L.contextSizeRange.upperBound)"))
        let warn = RunSettingKey.contextWarnAt.info.accepts
        #expect(warn.contains("\(L.contextWarnAtRange.lowerBound)"))
        #expect(warn.contains("\(L.contextWarnAtRange.upperBound)"))
        #expect(warn.contains("\(L.contextWarnAtDefault)"))
        let act = RunSettingKey.contextActAt.info.accepts
        #expect(act.contains("\(L.contextActAtRange.lowerBound)"))
        #expect(act.contains("\(L.contextActAtRange.upperBound)"))
        #expect(act.contains("\(L.contextActAtDefault)"))
        for value in L.contextAtActValues {
            #expect(RunSettingKey.contextAtAct.info.accepts.contains(value))
        }
    }

    @Test func helpListNamesEverySavableKeyWithText() {
        let help = RunSettingKey.helpList()
        for key in RunSettingKey.savable where !key.info.accepts.isEmpty {
            #expect(help.contains(key.rawValue))
        }
    }
}
