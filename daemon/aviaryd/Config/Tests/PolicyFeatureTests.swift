import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The feature switches and the access lists: read from the policy only, every feature on and every kind and answer allowed when
/// there is none.
@Suite struct PolicyFeatureTests {
    typealias P = PolicyFoldTests

    /// Security negative test: a feature forced off is refused with the policy's id, version and
    /// key; forced on or absent it passes.
    @Test func aForcedOffFeatureIsRefusedNamingThePolicy() throws {
        for feature in PolicyFeature.allCases {
            let policy = try P.policy(force: #"{"features": {"\#(feature.rawValue)": false}}"#)
            #expect(!PolicyGate.isOn(feature, under: policy))
            do {
                try PolicyGate.checkFeature(feature, under: policy)
                Issue.record("\(feature) was not refused")
            } catch {
                #expect(error.code == .invalidState)
                #expect(error.message.contains("acme") && error.message.contains("version 7"))
                #expect(error.message.contains("features.\(feature.rawValue)"))
            }
            for other in PolicyFeature.allCases where other != feature {
                try PolicyGate.checkFeature(other, under: policy)
            }
        }
    }

    /// An `allow` that leaves out `true` turns the feature off too; one that keeps it does not.
    @Test func anAllowWithoutTrueTurnsTheFeatureOff() throws {
        let off = try P.policy(allow: #"{"features.memory": [false]}"#)
        #expect(!PolicyGate.isOn(.memory, under: off))
        let either = try P.policy(allow: #"{"features.memory": [true, false]}"#)
        #expect(PolicyGate.isOn(.memory, under: either))
        let forcedOn = try P.policy(force: #"{"features": {"memory": true}}"#)
        try PolicyGate.checkFeature(.memory, under: forcedOn)
    }

    /// With no policy every feature is on, every kind is allowed and every answer offered.
    @Test func withNoPolicyEverythingIsAsBefore() throws {
        for feature in PolicyFeature.allCases {
            #expect(PolicyGate.isOn(feature, under: nil))
            try PolicyGate.checkFeature(feature, under: nil)
        }
        let defaults = try effective()
        for kind in AccessRequestKind.allCases {
            #expect(PolicyGate.allowsAccessKind(kind, effective: nil, under: nil))
            #expect(PolicyGate.allowsAccessKind(kind, effective: defaults, under: nil))
        }
        #expect(PolicyGate.allowedAnswers(effective: nil, under: nil) == nil)
        #expect(PolicyGate.allowedAnswers(effective: defaults, under: try P.policy()) == nil)
    }

    /// Security negative test: `access.kinds` narrows the kinds, by `allow` and by `force`.
    /// A forced list reaches the folded configuration as it is (merge `replace`).
    @Test func accessKindsNarrowTheKinds() throws {
        let allowed = try P.policy(allow: #"{"access.kinds": ["host", "port"]}"#)
        let narrowed = try effective(
            global: #"{"access": {"kinds": ["host", "port"]}}"#, policy: allowed)
        #expect(PolicyGate.allowsAccessKind(.host, effective: narrowed, under: allowed))
        #expect(PolicyGate.allowsAccessKind(.port, effective: narrowed, under: allowed))
        for kind in [AccessRequestKind.folder, .root, .ssh, .path] {
            #expect(!PolicyGate.allowsAccessKind(kind, effective: narrowed, under: allowed))
            // The `allow` bounds the kinds even when a stored list holds more.
            #expect(!PolicyGate.allowsAccessKind(kind, effective: nil, under: allowed))
        }
        let forced = try P.policy(force: #"{"access": {"kinds": ["folder"]}}"#)
        let folded = try effective(policy: forced)
        #expect(PolicyGate.allowsAccessKind(.folder, effective: folded, under: forced))
        for kind in AccessRequestKind.allCases where kind != .folder {
            #expect(!PolicyGate.allowsAccessKind(kind, effective: folded, under: forced))
        }
    }

    /// A forced `access.kinds` or `access.answers` is the
    /// list, not added to the defaults' list, so `aviary config` shows what the gate enforces.
    @Test func aForcedAccessListIsTheList() throws {
        let forced = try P.policy(
            force: #"{"access": {"kinds": ["folder"], "answers": ["once"]}}"#)
        let tree = PrecedenceFold.fold(
            [F.defaults, try F.level(.global, #"{"access": {"kinds": ["host"]}}"#)],
            policy: forced
        ).tree
        #expect(tree.node(at: PolicyGate.accessKindsPath)?.sequence?.map(\.string) == ["folder"])
        #expect(
            tree.node(at: PolicyGate.accessAnswersPath)?.sequence?.map(\.string) == ["once"])
        // A person's file may not save other entries under the force.
        let file = try F.level(.global, #"{"access": {"kinds": ["folder", "root"]}}"#)
        #expect(throws: AviaryError.self) { try PolicyGate.checkFile(file.tree, under: forced) }
    }

    /// Security negative test: the person's own narrower `access.kinds`
    /// and `access.answers`, and a policy `defaults` value, narrow the run's kinds and answers.
    @Test func thePersonsOwnAccessListsAndPolicyDefaultsCount() throws {
        let person = try effective(
            global: #"{"access": {"kinds": ["host"], "answers": ["once"]}}"#)
        #expect(PolicyGate.allowsAccessKind(.host, effective: person, under: nil))
        #expect(!PolicyGate.allowsAccessKind(.root, effective: person, under: nil))
        #expect(PolicyGate.allowedAnswers(effective: person, under: nil) == [.once, .deny])
        let byDefault = try P.policy(defaults: #"{"access": {"answers": ["session"]}}"#)
        let folded = try effective(policy: byDefault)
        #expect(
            PolicyGate.allowedAnswers(effective: folded, under: byDefault) == [.session, .deny])
    }

    /// Security negative test: `access.answers` narrows the answers; `deny` always stays.
    @Test func accessAnswersNarrowTheAnswersAndKeepDeny() throws {
        let policy = try P.policy(allow: #"{"access.answers": ["once"]}"#)
        #expect(PolicyGate.allowedAnswers(effective: nil, under: policy) == [.once, .deny])
        let none = try P.policy(force: #"{"access": {"answers": []}}"#)
        let folded = try effective(policy: none)
        #expect(PolicyGate.allowedAnswers(effective: folded, under: none) == [.deny])
    }

    /// The request carries the policy's answers: the dialog offers only those and `deny`.
    @Test func aRequestOffersOnlyThePolicysAnswers() {
        var request = AccessRequest(
            id: "r", runId: "x", kind: .host, target: "a.example", source: .agent, raisedAt: 0)
        #expect(request.answers == [.deny, .once, .session, .project])
        request.policyAnswers = [.session, .deny]
        #expect(request.answers == [.deny, .session])
        request.policyAnswers = []
        #expect(request.answers == [.deny])
    }

    // MARK: The folded switch

    typealias F = PrecedenceFoldTests

    /// The switches of a fold of the defaults, an optional Global value and an optional policy.
    private func switches(global: String? = nil, policy: PolicyDocument? = nil) throws
        -> FeatureSwitches
    {
        var levels = [F.defaults]
        if let global { levels.append(try F.level(.global, global)) }
        let tree = PrecedenceFold.fold(levels, policy: policy).tree
        return FeatureSwitches(tree: tree, policy: policy)
    }

    /// Fixed point: the defaults alone, with no policy, leave every feature on.
    @Test func theDefaultsLeaveEveryFeatureOn() throws {
        let on = try switches()
        for feature in PolicyFeature.allCases {
            #expect(on.isOn(feature))
            try on.check(feature)
        }
        #expect(FeatureSwitches(effective: .object([:]), policy: nil) == .allOn)
    }

    /// Security negative test: the person's own `features.containers: false` turns containers
    /// off, with a message naming the key, and leaves the others on.
    @Test func thePersonsOwnFalseTurnsTheFeatureOff() throws {
        let off = try switches(global: #"{"features": {"containers": false}}"#)
        #expect(!off.isOn(.containers))
        do {
            try off.check(.containers)
            Issue.record("containers were not refused")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("features.containers"))
        }
        for other in PolicyFeature.allCases where other != .containers {
            #expect(off.isOn(other))
        }
    }

    /// Security negative test: a policy `defaults` of false turns the feature off when the
    /// person sets nothing; the person's own true wins over a default, never over a `force`.
    @Test func aPolicyDefaultCountsAndAForceWins() throws {
        let byDefault = try P.policy(defaults: #"{"features": {"browser": false}}"#)
        #expect(!(try switches(policy: byDefault)).isOn(.browser))
        let personOn = #"{"features": {"browser": true}}"#
        #expect(try switches(global: personOn, policy: byDefault).isOn(.browser))
        let forced = try P.policy(force: #"{"features": {"browser": false}}"#)
        #expect(!(try switches(global: personOn, policy: forced)).isOn(.browser))
    }

    /// The stored form of a fold of the defaults, an optional Global value and a policy.
    private func effective(global: String? = nil, policy: PolicyDocument? = nil) throws
        -> RecordJSON
    {
        var levels = [F.defaults]
        if let global { levels.append(try F.level(.global, global)) }
        let tree = PrecedenceFold.fold(levels, policy: policy).tree
        let data = try CanonicalJSON.encode(try EffectiveConfig.jsonValue(of: tree))
        return try JSONDecoder().decode(RecordJSON.self, from: data)
    }

    /// A run's stored `effectiveConfig` reads the same as the folded tree it was made from.
    @Test func theStoredFormReadsLikeTheTree() throws {
        let effective = RecordJSON.object([
            "features": .object(["memory": .bool(false), "browser": .bool(true)])
        ])
        let stored = FeatureSwitches(effective: effective, policy: nil)
        #expect(stored == (try switches(global: #"{"features": {"memory": false}}"#)))
        #expect(!stored.isOn(.memory) && stored.isOn(.browser))
    }
}
