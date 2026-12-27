import Foundation
import LocalAuthentication
import Odin
import Security
import Testing
import os

@testable import AviaryAccount

/// What the fake system was asked, as plain facts, and what it answers.
private final class Asked: Sendable {
    let state = OSAllocatedUnfairLock(initialState: [[String: String]]())
    let copy: OSStatus
    let update: OSStatus
    let add: OSStatus
    let delete: OSStatus

    init(
        copy: OSStatus = errSecSuccess, update: OSStatus = errSecSuccess,
        add: OSStatus = errSecSuccess,
        delete: OSStatus = errSecSuccess
    ) {
        (self.copy, self.update, self.add, self.delete) = (copy, update, add, delete)
    }

    func note(_ call: String, _ query: CFDictionary) {
        let query = query as? [String: Any] ?? [:]
        var facts = ["call": call]
        for (key, value) in query {
            if key == kSecUseAuthenticationContext as String {
                facts[key] = "\((value as? LAContext)?.interactionNotAllowed == true)"
            } else {
                facts[key] = "\(value)"
            }
        }
        state.withLock { [facts] in $0.append(facts) }
    }

    var calls: SessionKeychain.Calls {
        SessionKeychain.Calls(
            copy: {
                self.note("copy", $0)
                return (self.copy, self.copy == errSecSuccess ? Data("made-up".utf8) : nil)
            },
            add: {
                self.note("add", $0)
                return self.add
            },
            update: { query, _ in
                self.note("update", query)
                return self.update
            },
            delete: {
                self.note("delete", $0)
                return self.delete
            })
    }
}

@Suite struct SessionKeychainTests {
    private let name = "client@https://a.example"

    @Test func everyQueryIsQuietLocalAndOfItsOwnService() throws {
        let asked = Asked(update: errSecItemNotFound)
        let store = SessionKeychain(service: "test.service", calls: asked.calls)
        _ = try store.read(name)
        try store.write(Secret("made-up"), as: name)
        try store.remove(name)
        let calls = asked.state.withLock { $0 }
        #expect(calls.map { $0["call"] } == ["copy", "update", "add", "delete"])
        for facts in calls {
            #expect(facts[kSecAttrService as String] == "test.service")
            #expect(facts[kSecAttrAccount as String] == name)
            #expect(facts[kSecUseAuthenticationContext as String] == "true")
            #expect(facts[kSecAttrSynchronizable as String] == "false")
            #expect(facts[kSecUseDataProtectionKeychain as String] == nil)
        }
        #expect(
            calls[2][kSecAttrAccessible as String]
                == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    @Test(arguments: [
        errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled, errSecMissingEntitlement,
    ])
    func aKeychainThatDoesNotAnswerIsNeverAnEmptyOne(status: OSStatus) {
        let asked = Asked(copy: status, update: status, delete: status)
        let store = SessionKeychain(service: "test.service", calls: asked.calls)
        let problem = SessionStoreProblem(status: status)
        #expect(throws: problem) { try store.read(name) }
        #expect(throws: problem) { try store.write(Secret("made-up"), as: name) }
        #expect(throws: problem) { try store.remove(name) }
        #expect(AccountProblem.from(problem) == .keychainUnavailable)
        #expect(asked.state.withLock { $0 }.allSatisfy { $0["call"] != "add" })
    }

    @Test func nothingThereIsNoProblem() throws {
        let asked = Asked(copy: errSecItemNotFound, delete: errSecItemNotFound)
        let store = SessionKeychain(service: "test.service", calls: asked.calls)
        #expect(try store.read(name) == nil)
        try store.remove(name)
    }

    @Test func onlyTheAppOnTheRealFolderHasTheRealName() {
        let real = SessionKeychain.realService
        let app = "com.iraven.aviary"
        #expect(SessionKeychain.service(bundleID: app, realRoot: true) == real)
        #expect(SessionKeychain.service(bundleID: app, realRoot: false) == real + ".preview")
        #expect(
            SessionKeychain.service(bundleID: app + ".designtry", realRoot: true)
                == real + ".designtry")
    }

    /// The system's own Keychain, with a made-up value under a service of its own, which it removes.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AVIARY_KEYCHAIN_ROUND_TRIP"] == "1"))
    func roundTrip() throws {
        let store = SessionKeychain(service: "com.iraven.aviary.account.roundtrip-test")
        defer { try? store.remove(name) }
        try store.write(Secret("made-up-1"), as: name)
        try store.write(Secret("made-up-2"), as: name)
        #expect(try store.read(name)?.reveal() == "made-up-2")
        try store.remove(name)
        #expect(try store.read(name) == nil)
    }
}
