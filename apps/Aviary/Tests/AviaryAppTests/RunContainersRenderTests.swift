import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The Containers tab with two running and one exited container and an open log, the empty
/// tab, and the tab of an older image, in both colour schemes, to `.build/render/`. It checks
/// only that each image is a non-empty PNG; looks are judged by a person.
@MainActor @Suite struct RunContainersRenderTests {
    /// A fixed list and one log.
    struct FixedContainers: RunContainersClient {
        let rows: [ContainerRow]
        var supported = true
        let log: String

        func containers(_ request: ContainersRequest) async throws -> ContainersReply {
            ContainersReply(
                runId: request.runId, supported: supported, containers: rows, listedAt: 1)
        }

        func containerLog(_ request: ContainerLogRequest) async throws -> ContainerLogReply {
            ContainerLogReply(
                runId: request.runId, id: request.id, supported: supported,
                data: Data(log.utf8), next: log.utf8.count, missed: false)
        }

        func containerAction(_ request: ContainerActionRequest) async throws
            -> ContainerActionReply
        {
            ContainerActionReply(runId: request.runId, id: request.id, action: request.action)
        }
    }

    private static var started: Int { Int(ModelFixture.now.timeIntervalSince1970) - 754 }

    static let rows: [ContainerRow] = [
        ContainerRow(
            id: "a1", name: "shop-web-1", image: "docker.io/library/nginx:1.27",
            ports: "0.0.0.0:8080->80/tcp", project: "shop", state: .running, exitCode: -1,
            startedAt: started),
        ContainerRow(
            id: "b2", name: "shop-db-1", image: "docker.io/library/postgres:16",
            ports: "5432/tcp", project: "shop", state: .running, exitCode: -1,
            startedAt: started - 60),
        ContainerRow(
            id: "c3", name: "migrate", image: "docker.io/library/alpine:3.20", ports: "",
            project: "", state: .exited, exitCode: 1, startedAt: started - 120),
    ]

    static let log = """
        /docker-entrypoint.sh: Configuration complete; ready for start up
        2026/12/14 10:02:11 [notice] 1#1: nginx/1.27.3
        2026/12/14 10:02:11 [notice] 1#1: start worker processes
        10.88.0.1 - - [14/Dec/2026:10:02:40 +0000] "GET / HTTP/1.1" 200 615 "-" "curl/8.5.0"
        10.88.0.1 - - [14/Dec/2026:10:03:02 +0000] "GET /api/cart HTTP/1.1" 502 157 "-" "curl/8.5.0"
        2026/12/14 10:03:02 [error] 29#29: *3 connect() failed (111: Connection refused)
        """

    private func render(_ model: RunContainersModel, name: String, scheme: ColorScheme) throws {
        let run = ModelFixture.sampleRuns[0]
        let view = RunTracePage(
            run: run, now: ModelFixture.now, showsPanel: false, timeline: nil, network: nil,
            feed: nil, tab: .constant(.containers), containers: model)
        try RunPicture.write(
            view, name: name, scheme: scheme, size: CGSize(width: 1100, height: 560),
            padding: Tokens.Spacing.l)
    }

    private func model(_ client: FixedContainers) -> RunContainersModel {
        RunContainersModel(
            client: client, runId: ModelFixture.sampleRuns[0].id, runActive: true)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func twoRunningOneExitedWithLog(scheme: ColorScheme) async throws {
        let model = model(FixedContainers(rows: Self.rows, log: Self.log))
        await model.refresh()
        await model.select("a1")
        #expect(model.groups.count == 2)
        #expect(!model.logText.isEmpty)
        try render(model, name: "runs-containers", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = model(FixedContainers(rows: [], log: ""))
        await model.refresh()
        try render(model, name: "runs-containers-empty", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func olderImage(scheme: ColorScheme) async throws {
        let model = model(FixedContainers(rows: [], supported: false, log: ""))
        await model.refresh()
        try render(model, name: "runs-containers-older-image", scheme: scheme)
    }
}
