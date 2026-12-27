import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The button of `config.yaml` in Settings, and what is not known before the service answers.
@MainActor @Suite struct ConfigFileButtonTests {
    private final class Client: ChangesClient, ServerPolicyClient, @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: String]
        private let refusal: String?
        private(set) var saves: [(path: String, text: String, base: String)] = []

        init(files: [String: String] = [:], refusal: String? = nil) {
            self.files = files
            self.refusal = refusal
        }

        func readConfig(path: String) async throws -> AccountConfigFile {
            let text = lock.withLock { files[path] }
            return AccountConfigFile(
                path: path, exists: text != nil, text: text ?? "", hash: text == nil ? "" : "h")
        }
        func saveConfig(path: String, text: String, baseHash: String) async throws {
            if let refusal { throw AviaryError(.conflict, message: refusal) }
            lock.withLock {
                saves.append((path, text, baseHash))
                files[path] = text
            }
        }

        func serverPolicy() async throws -> ServerPolicyReply { ServerPolicyReply() }
        func takeServerPolicy(_ request: TakeServerPolicyRequest) async throws
            -> ServerPolicyReply
        { ServerPolicyReply() }
        func reportFetchFailure(_ request: ReportFetchFailureRequest) async throws
            -> ServerPolicyReply
        { ServerPolicyReply() }
        func forgetServerPolicy() async throws -> ServerPolicyReply { ServerPolicyReply() }
        func changeSets(runId: String) async throws -> [ChangeSetSummary] { [] }
        func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
            throw CancellationError()
        }
        func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
            throw CancellationError()
        }
        func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary {
            throw CancellationError()
        }
        func undo(_ request: ApplyRef) async throws -> ApplyResult { throw CancellationError() }
        func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
            throw CancellationError()
        }
        func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
            throw CancellationError()
        }
    }

    private func model(_ client: Client?) -> AppModel {
        let home = URL(fileURLWithPath: "/h", isDirectory: true)
        let roots = try! PreviewRoots(
            configRoot: URL(fileURLWithPath: "/h/.aviary-preview"),
            dataRoot: URL(fileURLWithPath: "/h/Library/Application Support/Aviary Preview"),
            home: home)
        return AppModel(
            supervisor: FakeSupervisor(), client: FakeClient(), roots: roots, home: home,
            appVersion: "1.2", diskFree: { 42 }, fileExists: { _ in false },
            sleep: { _ in }, changesClient: client)
    }

    @Test func theFileIsMadeWithNoValue() async throws {
        let client = Client()
        let model = model(client)
        #expect(!model.configFileExists)
        #expect(await model.makeConfigFile())
        #expect(model.configFileExists && model.configFileError == nil)
        let save = try #require(client.saves.first)
        #expect(save.path == model.configFilePath && save.base.isEmpty)
        let lines = save.text.split(separator: "\n").filter { !$0.hasPrefix("#") }
        #expect(lines == ["schema: 1", "kind: Global"])
        #expect(save.text.contains("aviary config keys"))
    }

    @Test func aFileThatIsThereIsNeverWritten() async {
        let client = Client(files: ["/h/.aviary-preview/config.yaml": "schema: 1\n"])
        let model = model(client)
        #expect(await model.makeConfigFile())
        #expect(client.saves.isEmpty && model.configFileExists)
    }

    @Test func aRefusalIsSaid() async {
        let model = model(Client(refusal: "The file changed."))
        #expect(await model.makeConfigFile() == false)
        #expect(!model.configFileExists && model.configFileError?.contains("changed") == true)
        let away = self.model(nil)
        #expect(await away.makeConfigFile() == false)
        #expect(away.configFileError != nil)
    }

    @Test func imagesAreNotMissingBeforeTheFirstAnswer() async {
        let model = makeModel()
        #expect(!model.imagesLoaded)
        await model.refresh()
        #expect(model.imagesLoaded)
    }

    @Test func countsAreLoadingAndNotZero() {
        let use = SessionUse(events: [])
        let loading = use.hostLines(duration: "2 s", loading: true)
        let waiting = loading.filter(\.isLoading).map(\.key)
        #expect(waiting == ["Requests", "Blocked", "Sent", "Received"])
        let known = use.hostLines(duration: nil).filter(\.isLoading)
        #expect(known.isEmpty)
        let run = RunSummary(
            id: "run_1", projectId: "p", agentId: "claude-code", state: .running, cwd: "/p/shop",
            profile: "default")
        func network(_ mode: NetworkMode?, _ loading: Bool) -> EnvironmentLine? {
            RunEnvironmentText.lines(
                run: run, machine: nil, head: nil, network: mode, networkLoading: loading
            ).first { $0.key == "Network" }
        }
        #expect(network(nil, true)?.isLoading == true)
        #expect(network(nil, false)?.isLoading == false)
        #expect(network(.allowlist, true)?.isLoading == false)
    }
}
