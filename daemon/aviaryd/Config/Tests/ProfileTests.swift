import AviaryKit
import Testing

@testable import AviaryConfig

/// Checks the four security profiles against the table.
@Suite struct ProfileTests {
    @Test func everyProfileIsTheRowOfSection7_3() {
        let directReason = ChangeHandling.notApplicable(reason: "direct writes")
        let table: [(SecurityProfile, FilesystemMode, NetworkMode, GuestUser, ChangeHandling)] = [
            (.strict, .isolated, .allowlist, .agent, .apply(.manual)),
            (.openNetwork, .isolated, .open, .agent, .apply(.manual)),
            (.direct, .direct, .open, .agent, directReason),
            (.fullAccess, .direct, .open, .root, directReason),
        ]
        #expect(table.map(\.0) == SecurityProfile.allCases)
        for (profile, filesystem, network, user, changes) in table {
            let d = profile.dimensions
            #expect(d.filesystemMode == filesystem, "\(profile)")
            #expect(d.networkMode == network, "\(profile)")
            #expect(d.guestUser == user, "\(profile)")
            #expect(d.changeHandling == changes, "\(profile)")
        }
    }

    @Test func namesAreTheValuesOfRunProfile() throws {
        #expect(
            SecurityProfile.allCases.map(\.rawValue) == [
                "strict", "open-network", "direct", "full-access",
            ])
        let set = try SchemaFileTests.SchemaSet.load()
        let schema = set.resolve("defs-v1.schema.json#/$defs/securityProfile", from: "")
        let names = SecurityProfile.allCases.map { SchemaFileTests.JSONValue.string($0.rawValue) }
        #expect(schema?.node["enum"] == .array(names))
    }

    /// New runs and projects use the open network; the other
    /// three dimensions stay those of strict.
    @Test func theBuiltInDefaultIsOpenNetwork() {
        #expect(SecurityProfile.builtInDefault == .openNetwork)
        let base = SecurityProfile.builtInDefault.dimensions
        let strict = SecurityProfile.strict.dimensions
        #expect(base.networkMode == .open)
        #expect(base.filesystemMode == strict.filesystemMode && base.guestUser == strict.guestUser)
        #expect(base.changeHandling == strict.changeHandling)
        #expect(SecurityProfile(rawValue: "open-network") == .openNetwork)
        #expect(SecurityProfile(rawValue: "full-access") == .fullAccess)
        #expect(SecurityProfile(rawValue: "custom") == nil)
    }

    @Test func dimensionKeysAreTheFourKeysOfSection7_2() {
        #expect(
            SecurityProfile.dimensionKeys.map(\.description) == [
                "run.filesystem.mode", "run.network.mode", "run.guest.user", "run.changes.apply",
            ])
    }

    @Test func expansionSetsEveryApplicableDimension() {
        func pairs(_ p: SecurityProfile) -> [String] {
            p.expansion.map { "\($0.key)=\($0.value)" }
        }
        #expect(
            pairs(.strict) == [
                "run.filesystem.mode=isolated", "run.network.mode=allowlist",
                "run.guest.user=agent", "run.changes.apply=manual",
            ])
        #expect(
            pairs(.openNetwork) == [
                "run.filesystem.mode=isolated", "run.network.mode=open", "run.guest.user=agent",
                "run.changes.apply=manual",
            ])
        #expect(
            pairs(.direct) == [
                "run.filesystem.mode=direct", "run.network.mode=open", "run.guest.user=agent",
            ])
        #expect(
            pairs(.fullAccess) == [
                "run.filesystem.mode=direct", "run.network.mode=open", "run.guest.user=root",
            ])
    }

    @Test func eachProfileMatchesItsOwnDimensions() {
        for profile in SecurityProfile.allCases {
            let d = profile.dimensions
            var applies: [ChangeApplyMode?] = []
            switch d.changeHandling {
            case .apply(let mode): applies = [mode]
            case .notApplicable: applies = [nil, .manual, .automatic]
            }
            for apply in applies {
                let found = SecurityProfile.matching(
                    filesystemMode: d.filesystemMode, networkMode: d.networkMode,
                    guestUser: d.guestUser, changeApply: apply)
                #expect(found == profile, "\(profile) with apply \(String(describing: apply))")
            }
        }
    }

    @Test func anyOtherMixIsCustom() {
        let mixes: [(FilesystemMode, NetworkMode, GuestUser, ChangeApplyMode?)] = [
            (.isolated, .allowlist, .agent, .automatic),
            (.isolated, .allowlist, .root, .manual),
            (.isolated, .open, .agent, nil),
            (.direct, .allowlist, .agent, nil),
            (.direct, .open, "builder", nil),
        ]
        for (filesystem, network, user, apply) in mixes {
            let found = SecurityProfile.matching(
                filesystemMode: filesystem, networkMode: network, guestUser: user,
                changeApply: apply)
            #expect(found == nil, "\(filesystem) \(network) \(user.name)")
        }
    }
}
