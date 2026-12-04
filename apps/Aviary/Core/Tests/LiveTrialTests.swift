import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The real trial of plan M6 task 8: the live model against a built app bundle, a real launchd
/// job, a real daemon and a real base image build. It runs only when both variables are set,
/// and only under a trial folder, never under the preview's or the release's own folders:
///
///     AVIARY_M6_TRIAL_APP=<path to Aviary.app> AVIARY_M6_TRIAL_DIR=<empty folder> \
///         swift test --filter LiveTrialTests
@MainActor @Suite("Live trial", .serialized)
struct LiveTrialTests {
    nonisolated static var settings: (app: String, folder: String)? {
        let env = ProcessInfo.processInfo.environment
        guard let app = env["AVIARY_M6_TRIAL_APP"], let folder = env["AVIARY_M6_TRIAL_DIR"],
            folder.contains("/Library/Caches/aviary-m6-trial")
        else { return nil }
        return (app, folder)
    }

    private func jobLoaded(_ label: String) async throws -> Bool {
        try await LiveProcessRunner().run(
            "/bin/launchctl", ["print", "gui/\(getuid())/\(label)"]
        ).status == 0
    }

    @Test(.enabled(if: LiveTrialTests.settings != nil), .timeLimit(.minutes(20)))
    func startBuildAndShutdown() async throws {
        let (app, folder) = try #require(Self.settings)
        let bundle = try #require(Bundle(path: app))
        let root = folder + "/root"
        let model = AppModel.live(
            bundle: bundle,
            environment: ["AVIARY_ROOT": root, "AVIARY_DATA_ROOT": folder + "/data"])
        let label =
            "com.iraven.aviary.preview." + String(ServiceName.debug(root: root).suffix(8))

        await model.start()
        #expect(model.service.isRunning, "service: \(model.service)")
        #expect(try await jobLoaded(label))
        #expect(FileManager.default.isExecutableFile(atPath: root + "/bin/aviary"))

        // The app may have started a build by itself (ruling K2); `buildBase` joins it.
        await model.waitForBaseBuild()
        if model.baseImage?.status != .ready {
            await model.buildBase()
            for line in model.buildLog.suffix(15) { print("build:", line) }
            #expect(
                model.baseBuild?.state == .succeeded,
                "error: \(model.baseBuildError ?? "none")")
        }
        #expect(model.service.isRunning, "service after build: \(model.service)")
        #expect(model.baseImage?.status == .ready)
        print("base:", String(describing: model.baseImage))

        await model.shutdown()
        #expect(try await !jobLoaded(label))
    }
}
