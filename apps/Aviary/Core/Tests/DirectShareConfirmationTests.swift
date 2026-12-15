import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

struct DirectShareConfirmationTests {
    private static func defaults() -> UserDefaults {
        let name = "direct-confirm-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func onlyDirectChoicesAsk() {
        let defaults = Self.defaults()
        var choice = NewRunChoice(folder: "/tmp/proj", agentId: "a")
        #expect(!DirectShareConfirmation.needsConfirmation(choice, defaults: defaults))
        choice.filesystemMode = .direct
        #expect(DirectShareConfirmation.needsConfirmation(choice, defaults: defaults))
        choice.filesystemMode = nil
        for profile in ["direct", "full-access"] {
            choice.profile = profile
            #expect(DirectShareConfirmation.needsConfirmation(choice, defaults: defaults))
        }
        choice.profile = "strict"
        #expect(!DirectShareConfirmation.needsConfirmation(choice, defaults: defaults))
    }

    @Test func rememberedFolderDoesNotAskAgain() {
        let defaults = Self.defaults()
        var choice = NewRunChoice(folder: "/tmp/proj/", agentId: "a")
        choice.filesystemMode = .direct
        DirectShareConfirmation.remember(folder: "/tmp/proj/", in: defaults)
        #expect(!DirectShareConfirmation.needsConfirmation(choice, defaults: defaults))
        choice.folder = "/tmp/other"
        #expect(DirectShareConfirmation.needsConfirmation(choice, defaults: defaults))
    }

    @Test func noFolderNeverAsks() {
        var choice = NewRunChoice()
        choice.filesystemMode = .direct
        #expect(!DirectShareConfirmation.needsConfirmation(choice, defaults: Self.defaults()))
    }

    @Test func textNamesTheFolderAndTheProduct() {
        let title = DirectShareConfirmation.title(folder: "/Users/me/my-project")
        #expect(title == "Share my-project directly?")
        let body = DirectShareConfirmation.body(folder: "/Users/me/my-project")
        #expect(body.contains("write my-project directly"))
        #expect(body.contains("Aviary can't undo"))
        #expect(!body.contains("AgentBox"))
        let note = DirectShareConfirmation.protectedNote
        #expect(note.contains("lists risky changes at the end"))
        #expect(note.hasSuffix("use Direct mount only with an agent you trust."))
        #expect(!note.contains("asks you before"))
    }
}
