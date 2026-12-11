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

    @Test func retiredKeysAreNoKeyAnyMore() {
        #expect(RunSettingKey.retiredKeys.count == 8)
        for name in RunSettingKey.retiredKeys {
            #expect(RunSettingKey(rawValue: name) == nil, Comment(rawValue: name))
        }
        #expect(!RunSettingKey.helpList().contains("auto."))
        #expect(!RunSettingKey.helpList().contains("run.context"))
    }

    @Test func helpListNamesEverySavableKeyWithText() {
        let help = RunSettingKey.helpList()
        for key in RunSettingKey.savable where !key.info.accepts.isEmpty {
            #expect(help.contains(key.rawValue))
        }
    }
}

@Suite struct NetworkModeLabelTests {
    @Test func labelsNameTheModes() {
        #expect(RunSettingKey.networkModeLabel("allowlist") == "Allow list")
        #expect(RunSettingKey.networkModeLabel("open") == "Open, with a block list")
        #expect(RunSettingKey.networkModeLabel("blocked") == nil)
        #expect(RunSettingKey.networkMode.info.accepts.contains("block list"))
    }
}
