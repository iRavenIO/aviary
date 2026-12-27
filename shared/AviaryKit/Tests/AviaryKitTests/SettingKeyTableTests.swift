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
        for key in RunSettingKey.retiredKeys {
            #expect(!RunSettingKey.helpList().contains(key + " "), "\(key)")
        }
    }

    @Test func helpListNamesEverySavableKeyWithText() {
        let help = RunSettingKey.helpList()
        for key in RunSettingKey.savable where !key.info.accepts.isEmpty {
            #expect(help.contains(key.rawValue))
        }
    }
}

@Suite("SettingKeyTable schema words")
struct SettingKeySchemaWordsTests {
    private static var annotated: [ConfigKeyInfo] {
        // A BaseImage file names the image keys without their `image.` prefix; it adds no key.
        ConfigKind.allCases.filter { $0 != .baseImage }.flatMap { ConfigKeyTable.keys(for: $0) }
            .filter {
                $0.policyClass != nil
            }
    }

    @Test func everyPolicyOrPreferenceKeyHasTitleGroupAndHelp() {
        #expect(!Self.annotated.isEmpty)
        for key in Self.annotated {
            #expect(!(key.title ?? "").isEmpty, "\(key.path) title")
            #expect(!(key.group ?? "").isEmpty, "\(key.path) group")
            #expect(!(key.help ?? "").isEmpty, "\(key.path) help")
        }
    }

    @Test func everyGroupIsKnown() {
        for key in Self.annotated {
            #expect(RunSettingGroupName(rawValue: key.group ?? "") != nil, "\(key.path)")
        }
    }

    @Test func titlesHaveOneToFourWordsAndHelpIsOneLine() {
        for key in Self.annotated {
            let words = (key.title ?? "").split(separator: " ").count
            #expect((1...4).contains(words), "\(key.path)")
            #expect(!(key.help ?? "").contains("\n"), "\(key.path)")
            #expect(!(key.help ?? "").contains("\u{2014}"), "\(key.path)")
        }
    }

    @Test func titlesAreUniqueInAGroupAcrossAllKeys() {
        var paths: [String: Set<String>] = [:]
        for key in Self.annotated {
            // The Policy and Agent kinds repeat a key under a prefix; the key is one.
            var path = key.path
            for prefix in ["force.", "defaults.", "allow.", "agents.*."]
            where path.hasPrefix(prefix) {
                if prefix == "agents.*." && !path.dropFirst(prefix.count).hasPrefix("run.") {
                    continue
                }
                path = String(path.dropFirst(prefix.count))
            }
            paths["\(key.group ?? "")/\(key.title ?? "")", default: []].insert(path)
        }
        for (id, set) in paths {
            #expect(set.count == 1, Comment(rawValue: "\(id): \(set.sorted())"))
        }
    }

    @Test func theTwentyRowsKeepTheirTitlesAndGroups() {
        let expected: [RunSettingKey: (String, RunSettingGroupName)] = [
            .agentModel: ("Model", .agent), .agentEffort: ("Effort", .agent),
            .agentPermissions: ("Permissions", .agent),
            .vmProfile: ("Profile", .virtualMachine), .vmCpus: ("CPUs", .virtualMachine),
            .vmMemory: ("Memory", .virtualMachine), .networkMode: ("Mode", .network),
            .networkAllow: ("Allowed hosts", .network),
            .networkDeny: ("Blocked domains", .firewall),
            .networkBlockAddresses: ("Blocked addresses", .firewall),
            .networkBlockCountries: ("Blocked countries", .firewall),
            .networkTLSPassthrough: ("Bypass hosts", .firewall), .ports: ("Ports", .ports),
            .filesystemMode: ("Folder access", .folders),
            .filesystemVolumes: ("Further folders", .folders),
            .filesystemSyncFromMac: ("Sync from the Mac", .folders),
            .image: ("Image", .image), .agentMcpAllow: ("MCP servers", .agent),
            .agentSignIn: ("Sign-in", .agent), .agentHookSet: ("Hook set", .agent),
            .agentSubagents: ("Subagents", .agent), .agentFold: ("Fold turns", .agent),
            .contextSift: ("Output sifting", .context),
            .keepRunning: ("Keep running", .virtualMachine),
            .restart: ("Restart rule", .virtualMachine),
        ]
        #expect(expected.count == RunSettingKey.allCases.count)
        for key in RunSettingKey.allCases {
            #expect(key.info.title == expected[key]?.0, "\(key.rawValue)")
            #expect(key.info.group == expected[key]?.1, "\(key.rawValue)")
            #expect(!key.info.help.isEmpty, "\(key.rawValue)")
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
