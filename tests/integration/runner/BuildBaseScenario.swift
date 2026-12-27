import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryVM
import Foundation

/// Build the base image up to three times, then check the acceptance
/// list, inside a VM booted from the new base.
struct BuildBaseScenario: Scenario {
    static let attempts = 3
    /// The project of the check build. Its build fails on purpose at its last step.
    static let checkProject = "it-base-checks-000007"
    static let endStep = "it-checks-end"

    let info = ScenarioInfo(
        name: "build-base", task: 30, boots: true,
        summary: "Build the Claude Code base image and check its contents",
        steps: [
            CommonSteps.start,
            "Check the agent definition's version is pinned",
            "Up to 3 times: the base build through avx-imagebuilder and the shared "
                + "build driver, with aviary-guest-health as the guest",
            "Check: Ready; duration at most 600 s and real disk use at most 8 GB; the "
                + "manifest holds the Claude Code version, packages and setuid files",
            "Check build from the new base (project \(checkProject)): one step per check, then "
                + "a last step that fails on purpose so nothing is sealed",
            "Checks: claude's SHA-256 equals the one in the install script and claude --version "
                + "prints the pinned version; node is the pinned release; agent has uid 1000 and "
                + "no sudo; managed settings root:root 0644; console=hvc0 on the kernel command "
                + "line; serial-getty@hvc0 masked; snapd absent; openssh-server installed with ssh.service and ssh.socket masked and no host keys; no mise; "
                + "cloud-init disabled",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads:
            "In the build VM through av-netstack's Debug relay: apt packages from "
            + "ports.ubuntu.com (150 to 300 MB), Node.js (about 30 MB), Claude Code by its "
            + "native installer; the Ubuntu image only when smoke did not "
            + "leave it",
        vmBoots: "1 to 3 base builds, 1 check build")

    func run(_ h: Harness) async throws {
        let agent = try h.agent()
        try require(
            agent.install.isPinned,
            "The agent definition's version is not pinned yet.")
        let builder = BaseImageBuilder(
            driver: h.driver, tool: h.repo.imageBuilderTool,
            resources: h.resources, guest: h.guest,
            helperLog: { [log = h.log] line in
                log.event("imagebuilder", ["text": .string(line.text)])
            })
        var built: BaseBuildOutcome?
        for attempt in 1...Self.attempts {
            try h.guardian.check(.build, what: "base build \(attempt)")
            let outcome: BaseBuildOutcome
            do {
                outcome = try await builder.build(BaseBuildRequest(agent: agent))
            } catch {
                throw failure(error, while: "The base build")
            }
            let report = outcome.report
            var fields: [String: ResultField] = [
                "attempt": .int(Int64(attempt)), "outcome": .string(report.outcome.rawValue),
                "build": .string(report.buildId.rawValue), "durationMs": .int(outcome.durationMs),
                "downloadCached": .bool(outcome.downloadCached),
                "meetsDurationTarget": .bool(outcome.meetsDurationTarget),
                "meetsDiskTarget": .bool(outcome.meetsDiskTarget),
            ]
            if let bytes = outcome.diskBytes { fields["diskBytes"] = .int(bytes) }
            if let step = report.failedStep { fields["failedStep"] = .string(step) }
            if let message = report.message { fields["message"] = .string(message) }
            h.log.event("base-build", fields)
            if report.outcome == .built || report.outcome == .reused {
                built = outcome
                break
            }
        }
        guard let outcome = built, let image = outcome.report.image else {
            throw ScenarioFailure("No base build of \(Self.attempts) attempts made a version.")
        }
        try require(
            outcome.meetsDurationTarget,
            "The base build took \(outcome.durationMs / 1000) s, more than 600 s.")
        try require(
            outcome.meetsDiskTarget,
            "The base image uses \(outcome.diskBytes ?? -1) bytes, more than 8 GB.")

        let manifest = try h.manifest(of: image)
        h.log.event(
            "manifest",
            [
                "agentVersion": .string(manifest.agentVersion),
                "packages": .int(Int64(manifest.packages.installed.count)),
                "setuid": .int(Int64(manifest.setuid.count)),
                "guestVersion": .string(manifest.guestVersion),
            ])
        try require(
            manifest.agentVersion == agent.install.version,
            "The manifest names Claude Code \(manifest.agentVersion), not \(agent.install.version)."
        )
        try require(!manifest.packages.installed.isEmpty, "The manifest lists no package.")
        try require(!manifest.setuid.isEmpty, "The manifest lists no setuid or setgid file.")
        try require(
            manifest.packages.installed.contains { $0.name == "openssh-server" },
            "The manifest does not list openssh-server, which the SSH gate needs.")
        try require(
            !manifest.packages.installed.contains { $0.name == "snapd" },
            "The manifest lists snapd, which the base build removes.")

        let facts = try await runChecks(h, agent: agent)
        h.log.event(
            "base-checks", ["facts": .list(facts.keys.sorted().map { "\($0)=\(facts[$0]!)" })])
    }

    /// The check build: a Golden Image build from the new base whose steps are the checks.
    /// A run VM of this runner takes no commands, so a build VM, which boots a clone of the base and runs
    /// steps as root, is where the checks run. The last step fails on purpose: nothing is
    /// sealed and no version is made.
    func runChecks(_ h: Harness, agent: AgentDefinition) async throws -> [String: String] {
        let folder = h.roots.projects.appendingPathComponent(Self.checkProject, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var image: EffectiveImage
        do {
            image = try EffectiveImage(ConfigImage())
        } catch {
            throw failure(error, while: "Making the check image section")
        }
        image.steps = Self.checks(version: agent.install.version, node: try Self.pinnedNode(h)).map
        {
            EffectiveImage.Step(name: $0.0, run: $0.1, timeoutSeconds: 300)
        }
        image.steps.append(
            EffectiveImage.Step(
                name: Self.endStep,
                run: "echo 'aviary-it-probe: checks=done'\nexit 3\n", timeoutSeconds: 60))
        let request = GoldenBuildRequest(
            projectId: Self.checkProject, agent: agent, projectPath: folder.path, image: image,
            configSchema: Fixtures.schema,
            configHash: ContentHash.sha256Hex("\(Self.checkProject) \(h.stamp)"))
        let outcome = try await h.buildGolden(request, label: Self.checkProject)
        let facts = h.hooks.lastBuildWatch?.facts ?? [:]
        guard case .built(let report) = outcome else {
            throw ScenarioFailure("The check build did not run: \(outcome).")
        }
        guard report.failedStep == Self.endStep, facts["checks"] == "done" else {
            let output = (h.hooks.lastBuildWatch?.allLines ?? []).filter { $0.hasPrefix("step ") }
            throw ScenarioFailure(
                "The base check \(report.failedStep ?? "none") failed: "
                    + output.suffix(20).joined(separator: " | "))
        }
        return facts
    }

    /// The Node.js version the image builder installs, from the file the daemon reads too.
    static func pinnedNode(_ h: Harness) throws -> String {
        struct Pins: Decodable {
            struct Shared: Decodable { let node: Node }
            struct Node: Decodable {
                let version: String
                enum CodingKeys: String, CodingKey { case version = "Version" }
            }
            let shared: Shared
            enum CodingKeys: String, CodingKey { case shared = "shared" }
        }
        let data = try Data(contentsOf: h.repo.templates.appendingPathComponent("pins.json"))
        return try JSONDecoder().decode(Pins.self, from: data).shared.node.version
    }

    /// One step per check: a name and a bash script (run with `-euo pipefail` as root). A
    /// check prints its facts as probe lines and exits non-zero when it fails. `! command` does
    /// not fail under `set -e`, so every negative check is an `if`.
    static func checks(version: String, node: String) -> [(String, String)] {
        let pinned = StepFormat.shellQuoted(version)
        return [
            (
                "it-check-claude",
                """
                bin=$(su - agent -c 'command -v claude')
                real=$(readlink -f "$bin")
                got=$(sha256sum "$real" | cut -d' ' -f1)
                want=$(grep -Eo "^want='?[0-9a-f]{64}" /usr/local/libexec/aviary-install-claude-code | grep -Eo '[0-9a-f]{64}' | head -n1)
                printed=$(su - agent -c 'claude --version')
                echo "aviary-it-probe: claude.path=$real"
                echo "aviary-it-probe: claude.sha256=$got"
                echo "aviary-it-probe: claude.templateSha256=$want"
                echo "aviary-it-probe: claude.version=$printed"
                [ -n "$want" ] && [ "$got" = "$want" ]
                case "$printed" in *\(pinned)*) ;; *) exit 1 ;; esac

                """
            ),
            (
                "it-check-node",
                """
                printed=$(su - agent -c 'node --version')
                echo "aviary-it-probe: node.version=$printed"
                [ "$printed" = "v\(node)" ]

                """
            ),
            (
                "it-check-agent-user",
                """
                echo "aviary-it-probe: agent.uid=$(id -u agent)"
                echo "aviary-it-probe: agent.groups=$(id -nG agent)"
                [ "$(id -u agent)" = 1000 ]
                if id -nG agent | tr ' ' '\\n' | grep -qx -e sudo -e admin -e wheel; then exit 1; fi
                if command -v sudo >/dev/null && sudo -l -U agent 2>/dev/null | grep -q 'may run'; then exit 1; fi

                """
            ),
            (
                "it-check-managed-settings",
                """
                found=$(stat -c '%U:%G %a' /etc/claude-code/managed-settings.json)
                echo "aviary-it-probe: managedSettings=$found"
                [ "$found" = "root:root 644" ]

                """
            ),
            (
                "it-check-console",
                """
                echo "aviary-it-probe: cmdline=$(cat /proc/cmdline)"
                grep -qw console=hvc0 /proc/cmdline
                state=$(systemctl is-enabled serial-getty@hvc0.service 2>&1 || true)
                echo "aviary-it-probe: getty=$state"
                [ "$state" = masked ]

                """
            ),
            (
                "it-check-removed",
                """
                for p in snapd mise; do
                  if dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed'; then
                    echo "aviary-it-probe: installed=$p"
                    exit 1
                  fi
                done
                if command -v mise >/dev/null; then exit 1; fi
                for f in /usr/local/bin/mise /home/agent/.local/bin/mise; do
                  if [ -e "$f" ]; then exit 1; fi
                done
                echo "aviary-it-probe: removed=ok"

                """
            ),
            (
                "it-check-ssh-gate",
                """
                dpkg-query -W -f='${Version}' openssh-server | grep -q .
                for u in ssh.service ssh.socket; do
                  state=$(systemctl is-enabled "$u" 2>&1 || true)
                  echo "aviary-it-probe: $u=$state"
                  [ "$state" = masked ]
                done
                if ls /etc/ssh/ssh_host_* >/dev/null 2>&1; then
                  echo "aviary-it-probe: host keys present"
                  exit 1
                fi
                echo "aviary-it-probe: ssh-gate=ok"

                """
            ),
            (
                "it-check-cloud-init",
                """
                test -e /etc/cloud/cloud-init.disabled
                echo "aviary-it-probe: cloudInit=disabled"

                """
            ),
        ]
    }
}

extension Harness {
    /// The manifest of an image version.
    func manifest(of image: Image) throws -> ImageManifest {
        guard let record = image.manifest else {
            throw ScenarioFailure("\(image.id) has no manifest.")
        }
        do {
            return try ImageManifest.decode(try JSONEncoder().encode(record))
        } catch {
            throw failure(error, while: "Reading the manifest of \(image.id)")
        }
    }
}
