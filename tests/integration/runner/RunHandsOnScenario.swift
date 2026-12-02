import Darwin
import Foundation

// `run-hands-on`: not a check. It sets up what a run scenario sets up (scratch roots, the images,
// a daemon registered with launchd) and then waits, so the owner can drive `aviary run` by hand
// in a real terminal. Nothing here touches the real `~/.aviary`. It is in no gate and in no
// Makefile list.

struct RunHandsOnScenario: HostScenario {
    static let limit: Duration = .seconds(2 * 3600)

    let info = ScenarioInfo(
        name: "run-hands-on", task: 19, boots: true,
        summary: "For the owner: a daemon and a scratch project to try `aviary run` by hand",
        steps: RunKit.steps + [
            "Write `.build/hands-on-aviary`, a script that runs the built `aviary` in the scratch "
                + "project with the scratch roots",
            "Wait until `.build/hands-on.stop` exists (or 2 hours, or Ctrl-C), then stop the "
                + "daemon and remove the scratch roots",
            RunKit.end,
        ],
        downloads: "none beyond the images", vmBoots: "one per `aviary run` the owner starts")

    /// The script: a fixed environment, the scratch project as the working folder.
    static func script(cli: String, project: String, environment: [String: String]) -> String {
        func quoted(_ text: String) -> String {
            "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let pairs = environment.sorted { $0.key < $1.key }
            .map { quoted("\($0.key)=\($0.value)") }.joined(separator: " ")
        return """
            #!/bin/sh
            cd \(quoted(project)) || exit 1
            exec /usr/bin/env -i \(pairs) "TERM=${TERM:-xterm-256color}" \(quoted(cli)) "$@"

            """
    }

    func runHosted(_ host: HostContext) async throws {
        let real = host.environment["AVIARY_HANDS_ON_AGENT"] == "real"
        let session = try await HostSession.open(
            host: host, agent: real ? .real : .bash, warmUp: real ? ["--version"] : ["-c", "true"])
        defer { session.closeNow() }
        try session.resetProject([
            ("README.md", "hands-on\n"), ("notes.txt", "one\ntwo\nthree\n"),
        ])
        let fm = FileManager.default
        let build = host.repo.root.appendingPathComponent(".build", isDirectory: true)
        let wrapper = build.appendingPathComponent("hands-on-aviary")
        let stop = build.appendingPathComponent("hands-on.stop")
        try? fm.removeItem(at: stop)
        defer { try? fm.removeItem(at: wrapper) }
        try Data(
            Self.script(
                cli: host.repo.cli.path, project: session.layout.projectRoot.path,
                environment: session.cliEnvironment()
            ).utf8
        ).write(to: wrapper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)

        print(
            """

            Ready. In another terminal, from the repository root:
                .build/hands-on-aviary run          (the agent: \(real ? "Claude Code" : "bash"))
                .build/hands-on-aviary ps
            The project is \(session.layout.projectRoot.path)
            To end: touch .build/hands-on.stop   (or Ctrl-C here)

            """)
        let began = ContinuousClock.now
        while !fm.fileExists(atPath: stop.path), ContinuousClock.now - began < Self.limit {
            try await Task.sleep(for: .seconds(1))
        }
        try? fm.removeItem(at: stop)
    }
}
