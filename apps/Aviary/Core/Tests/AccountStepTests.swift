import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct AccountStepTests {
    private func invite(
        _ address: String = "https://aviary.iraven.io", client: String? = nil,
        source: String = "default", required: Bool = false
    ) -> AccountInvite {
        AccountInvite(
            server: AccountServerInfo(address: address, clientID: client, source: source),
            problem: nil, required: required)
    }

    private func step(_ input: AccountStepInput) -> SetupStep {
        SetupModel.steps(
            service: .running(daemonVersion: "1", protocolVersion: 1),
            command: CommandStepInput(available: true, installed: true), credentials: [],
            account: input
        ).last!
    }

    @Test func onlyAnHttpsAddressOfTheServerIsOpened() {
        #expect(invite().page?.absoluteString == "https://aviary.iraven.io/account")
        for bad in ["http://aviary.iraven.io", "file:///etc", "https://", "not an address"] {
            #expect(invite(bad).page == nil)
            #expect(invite(bad).noPageReason != nil)
        }
        let problem = AccountInvite(server: nil, problem: "Broken file.", required: false)
        #expect(problem.page == nil && problem.noPageReason == "Broken file.")
    }

    @Test func freeIsSaidOfTheDefaultServerOnly() {
        #expect(invite().title == "Create your free account")
        #expect(invite().about.contains("free and open to everybody"))
        let company = invite(source: "managed")
        #expect(company.title == "Create your account")
        #expect(!company.about.contains("free"))
        #expect(invite(client: "c").canSignIn && !invite().canSignIn)
    }

    @Test func theStatesOfTheStep() {
        let fresh = step(AccountStepInput(invite: invite()))
        #expect(fresh.state == .toDo && fresh.canSkip && fresh.action == .account)
        #expect(step(AccountStepInput(invite: invite(), skipped: true)).state == .skipped)
        let opened = step(AccountStepInput(invite: invite(), pageOpened: true))
        #expect(opened.state == .done && opened.sentence == "Your browser shows the page.")
        let signed = step(AccountStepInput(invite: invite(), signedInName: "Ana"))
        #expect(signed.state == .done && signed.action == .none)
        let required = step(
            AccountStepInput(invite: invite(required: true), skipped: true))
        #expect(required.state == .toDo && !required.canSkip)
        #expect(required.sentence.contains("Your administrator asks you to sign in"))
        #expect(!invite(required: true).about.contains("works fully without"))
    }

    @MainActor @Test func aFinishedSetupDoesNotOpenAgainForTheNewStep() async throws {
        let defaults = MemoryDefaults()
        defaults.set(true, forKey: LaunchRule.launchedBeforeKey)
        defaults.set(true, forKey: SetupModel.finishedKey)
        #expect(LaunchRule.atLaunch(defaults: defaults) == .panel)
    }

    @Test func theSkipHasItsOwnKey() {
        #expect(SetupModel.accountSkippedKey != SetupModel.signInSkippedKey)
    }
}
