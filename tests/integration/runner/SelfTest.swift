import AviaryImages
import AviaryKit
import AviaryVM
import Foundation

/// `aviary-integration --self-test`: the runner's own checks with fake free-space and load
/// sources. It boots nothing, creates nothing outside a temporary folder and needs no
/// `AVIARY_ALLOW_VM`.
///
/// Spec is silent on where these checks live. They live here, so `--self-test` and the test
/// target `AviaryIntegrationRunnerTests` (Tests/SelfTestTests.swift) run the same list.
enum SelfTest {
    struct FakeLoad: LoadSource {
        let value: Double?
        let cpuCount: Int
        func oneMinuteLoad() -> Double? { value }
    }

    struct FakeDisk: DiskSource {
        let bytes: UInt64?
        func freeBytes(at folder: URL) throws -> UInt64 {
            guard let bytes else { throw ScenarioFailure("no answer") }
            return bytes
        }
    }

    /// One check: a name and a body that throws when it fails.
    struct Case: Sendable {
        let name: String
        let body: @Sendable () async throws -> Void
    }

    static let gigabyte = FreeSpace.gigabyte

    static func run(home: URL) async -> Int32 {
        var failed: [String] = []
        for item in cases {
            do {
                try await item.body()
                print("ok    \(item.name)")
            } catch {
                print("FAIL  \(item.name): \(error)")
                failed.append(item.name)
            }
        }
        print("\(cases.count - failed.count) of \(cases.count) self-test checks passed.")
        return failed.isEmpty ? 0 : 1
    }

    static func memoryLog() throws -> ResultLog {
        try ResultLog(scenario: "self-test", file: nil, echo: false)
    }

    static func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-it-selftest-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static let booting = Catalog.find("boot-hello")!.info
    static let validating = Catalog.find("config-validate")!.info

    static let cases: [Case] =
        gateCases + catalogCases + rootCases + guardCases + consoleCases
        + fixtureCases + waitCases

    // MARK: Gate

    static let gateCases: [Case] = [
        Case(name: "a booting scenario refuses without AVIARY_ALLOW_VM") {
            let refusal = VMGate.refusal(for: booting, environment: [:])
            try require(
                refusal?.contains("AVIARY_ALLOW_VM=1") == true, "no refusal: \(refusal ?? "nil")")
        },
        Case(name: "a booting scenario refuses AVIARY_ALLOW_VM other than 1") {
            for value in ["0", "true", "yes", " 1", ""] {
                try require(
                    VMGate.refusal(for: booting, environment: [VMGate.variable: value]) != nil,
                    "accepted \"\(value)\"")
            }
        },
        Case(name: "a booting scenario runs with AVIARY_ALLOW_VM=1") {
            try require(
                VMGate.refusal(for: booting, environment: [VMGate.variable: "1"]) == nil, "refused")
        },
        Case(name: "config-validate boots nothing and needs no gate") {
            try require(!validating.boots, "it is marked as booting")
            try require(VMGate.refusal(for: validating, environment: [:]) == nil, "refused")
        },
        Case(name: "every scenario but config-validate is gated") {
            for scenario in Catalog.all where scenario.info.name != "config-validate" {
                try require(scenario.info.boots, "\(scenario.info.name) is not gated")
            }
        },
        Case(name: "the command line refuses a booting scenario with exit 64") {
            let code = await RunnerCommand.main(
                ["boot-hello"], environment: [:], home: try temporaryFolder())
            try require(code == 64, "exit \(code)")
        },
    ]

    // MARK: Catalog, list and dry run

    static let catalogCases: [Case] = [
        Case(name: "the catalog holds every scenario of plan task 20, once") {
            let names = Catalog.all.map(\.info.name)
            for name in Catalog.plannedNames {
                try require(names.contains(name), "\(name) is missing")
            }
            try require(Set(names).count == names.count, "a name appears twice")
            try require(names.count == Catalog.plannedNames.count + 1, "\(names.count) scenarios")
        },
        Case(name: "the task numbers follow plan tasks 29 to 32") {
            let tasks = Dictionary(
                uniqueKeysWithValues: Catalog.all.map { ($0.info.name, $0.info.task) })
            try require(tasks["smoke"] == 29 && tasks["build-base"] == 30, "29 or 30 wrong")
            try require(tasks["measure-boot"] == 32, "32 wrong")
            for name in ["boot-hello", "golden", "failures", "rosetta", "retention"] {
                try require(tasks[name] == 31, "\(name) is not task 31")
            }
        },
        Case(name: "--list names every scenario and the gate") {
            let text = Catalog.listing()
            for scenario in Catalog.all {
                try require(text.contains(scenario.info.name), "\(scenario.info.name) not listed")
            }
            try require(text.contains("AVIARY_ALLOW_VM=1"), "the gate is not named")
        },
        Case(name: "every booting scenario lists the guard, health and cleanup steps") {
            for scenario in Catalog.all where scenario.info.boots {
                let steps = scenario.info.steps
                for common in [CommonSteps.guards, CommonSteps.health, CommonSteps.end] {
                    try require(steps.contains(common), "\(scenario.info.name) lacks a common step")
                }
            }
        },
        Case(name: "--dry-run prints the steps, the roots and the guard, and creates nothing") {
            let home = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: home) }
            let roots = IntegrationRoots(home: home)
            for scenario in Catalog.all {
                let text = Catalog.dryRun(
                    scenario.info, roots: roots, environment: [:],
                    load: FakeLoad(value: 1, cpuCount: 8), disk: FakeDisk(bytes: 50 * gigabyte))
                let info = scenario.info
                try require(text.contains("Scenario \(info.name)"), "\(info.name): no title")
                try require(text.contains(roots.root.path), "\(info.name): no root")
                for (number, step) in info.steps.enumerated() {
                    try require(
                        text.contains("\(number + 1). \(step)"), "\(info.name): step \(number + 1)")
                }
                if info.boots {
                    try require(text.contains("would refuse now"), "\(info.name): gate not shown")
                    try require(text.contains("would allow"), "\(info.name): guard not shown")
                }
            }
            try require(
                !FileManager.default.fileExists(atPath: roots.root.path), "the root was created")
        },
        Case(name: "--dry-run shows a guard refusal on a loaded Mac") {
            let home = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: home) }
            let text = Catalog.dryRun(
                booting, roots: IntegrationRoots(home: home), environment: [VMGate.variable: "1"],
                load: FakeLoad(value: 9.5, cpuCount: 8), disk: FakeDisk(bytes: 50 * gigabyte))
            try require(text.contains("would refuse: The 1-minute load average is 9.50"), text)
            try require(text.contains("it would boot VMs"), "gate line wrong")
        },
        Case(name: "the --dry-run command exits 0 and an unknown scenario exits 64") {
            let home = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: home) }
            let all = await RunnerCommand.main(["--dry-run", "all"], environment: [:], home: home)
            let unknown = await RunnerCommand.main(
                ["--dry-run", "nope"], environment: [:], home: home)
            try require(all == 0 && unknown == 64, "exits \(all), \(unknown)")
        },
    ]

    // MARK: Roots

    static let rootCases: [Case] = [
        Case(name: "the roots are ~/Library/Caches/aviary-m1 and its projects sibling (R3)") {
            let roots = IntegrationRoots(home: URL(fileURLWithPath: "/Users/someone"))
            try require(
                roots.root.path == "/Users/someone/Library/Caches/aviary-m1", roots.root.path)
            try require(
                roots.projects.path == "/Users/someone/Library/Caches/aviary-m1-projects",
                roots.projects.path)
            try require(roots.refusal() == nil, "refused: \(roots.refusal() ?? "")")
            for real in roots.forbidden {
                try require(!IntegrationRoots.isInside(roots.root, real), "inside \(real.path)")
                try require(!IntegrationRoots.isInside(real, roots.root), "holds \(real.path)")
            }
        },
        Case(name: "the overlap test sees inside, equal and neighbours") {
            let a = URL(fileURLWithPath: "/x/Library/Application Support/Aviary")
            try require(IntegrationRoots.isInside(a.appendingPathComponent("db"), a), "inside")
            try require(IntegrationRoots.isInside(a, a), "equal")
            try require(
                !IntegrationRoots.isInside(
                    URL(fileURLWithPath: "/x/Library/Application Support/Aviary2"), a),
                "a neighbour counted as inside")
        },
    ]

    // MARK: Guard

    static func evaluate(
        _ point: GuardPoint, free: UInt64?, load: Double?, cpus: Int = 8, checkLoad: Bool = true
    )
        -> GuardReading
    {
        BootGuard.evaluate(
            point: point, freeBytes: free, load: load, cpus: cpus, checkLoad: checkLoad)
    }

    static let guardCases: [Case] = [
        Case(name: "a build needs 13 GB free (ADR 0007)") {
            try require(evaluate(.build, free: 13 * gigabyte, load: 1).allowed, "13 GB refused")
            let low = evaluate(.build, free: 13 * gigabyte - 1, load: 1)
            try require(
                !low.allowed && low.refusal?.contains("13") == true, "\(low.refusal ?? "allowed")")
        },
        Case(name: "a boot needs 5 GB free (ADR 0007)") {
            try require(evaluate(.boot, free: 5 * gigabyte, load: 1).allowed, "5 GB refused")
            try require(
                !evaluate(.boot, free: 5 * gigabyte - 1, load: 1).allowed, "below 5 GB allowed")
        },
        Case(name: "the load average may equal the CPU count but not exceed it") {
            try require(evaluate(.boot, free: 50 * gigabyte, load: 8).allowed, "8 of 8 refused")
            let high = evaluate(.boot, free: 50 * gigabyte, load: 8.01)
            try require(
                !high.allowed && high.refusal?.contains("above the 8 CPUs") == true,
                "8.01 of 8 allowed")
            try require(
                !evaluate(.build, free: 50 * gigabyte, load: 12).allowed, "a build on a loaded Mac")
        },
        Case(name: "an unreadable load average or free space refuses") {
            try require(!evaluate(.boot, free: 50 * gigabyte, load: nil).allowed, "no load allowed")
            let reading = BootGuard.evaluate(
                point: .boot, freeBytes: nil, load: 1, cpus: 8, checkLoad: true,
                diskProblem: "no disk")
            try require(!reading.allowed, "no disk allowed")
        },
        Case(name: "with the load check off only free space counts (measure-boot)") {
            try require(
                evaluate(.boot, free: 50 * gigabyte, load: 40, checkLoad: false).allowed, "refused")
            try require(
                !evaluate(.boot, free: gigabyte, load: 40, checkLoad: false).allowed,
                "low disk allowed")
        },
        Case(name: "the guard records both values and throws on a refusal") {
            let log = try memoryLog()
            let guardian = BootGuard(
                load: FakeLoad(value: 3.25, cpuCount: 4), disk: FakeDisk(bytes: 20 * gigabyte),
                folder: URL(fileURLWithPath: "/nowhere"), log: log)
            let reading = try guardian.check(.build, what: "fake build")
            try require(reading.allowed, "refused")
            let line = log.allLines.last ?? ""
            for part in [
                "\"event\":\"guard\"", "\"load1\":3.25", "\"cpus\":4",
                "\"freeBytes\":\(20 * gigabyte)", "\"allowed\":true",
            ] {
                try require(line.contains(part), "\(part) not in \(line)")
            }
            let loaded = BootGuard(
                load: FakeLoad(value: 4.5, cpuCount: 4), disk: FakeDisk(bytes: 20 * gigabyte),
                folder: URL(fileURLWithPath: "/nowhere"), log: log)
            var threw = false
            do { try loaded.check(.boot, what: "fake boot") } catch { threw = true }
            try require(threw, "no throw above the CPU count")
            try require(
                log.allLines.last?.contains("\"allowed\":false") == true, "refusal not recorded")
            loaded.setLoadCheck(false)
            try require(
                try loaded.check(.boot, what: "fake loaded boot").allowed, "load check still on")
        },
    ]

    // MARK: Console

    static let consoleCases: [Case] = [
        Case(name: "health reports, Illegal instruction and a kernel Oops are findings") {
            let bad = [
                "aviary-health checksum: /usr/lib/aarch64-linux-gnu/libc.so.6: sha256 changed from a to b",
                "2026-11-20T09:30:00.000001Z aviary-health kernel: [  12.1] Unable to handle kernel paging request",
                "/bin/sh: line 1:  1234 Illegal instruction     (core dumped) ./x",
                "[   42.000000] Internal error: Oops: 0000000096000004 [#1] SMP",
                "Oops: general protection fault",
            ]
            for line in bad {
                try require(HealthScan.finding(in: line) != nil, "missed: \(line)")
            }
        },
        Case(name: "ordinary console lines are not findings") {
            let good = [
                "aviary-guest: Rosetta is registered for x86-64 binaries",
                "aviary-health started", "Oopsie daisy", "aviary-it-probe: gi3=ok",
                "[  OK  ] Started aviary-guest.service.",
            ]
            for line in good {
                try require(HealthScan.finding(in: line) == nil, "flagged: \(line)")
            }
        },
        Case(name: "a console watch sends findings and reads probe facts") {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let findings = Findings()
            let watch = ConsoleWatch(
                label: "vm-001", copyTo: folder.appendingPathComponent("c.log"), findings: findings,
                log: try memoryLog())
            for line in [
                "aviary-it-probe: start", "aviary-it-probe: machine-id=abc",
                "aviary-it-probe: a1-line=bind 1020 refused",
                "aviary-it-probe: a1-line=bind 1021 refused",
                "Illegal instruction", "aviary-it-probe: done",
            ] { watch.take(text: line) }
            watch.close()
            let facts = watch.facts
            try require(facts["machine-id"] == "abc", "machine-id \(facts["machine-id"] ?? "nil")")
            try require(facts["a1-line"] == "bind 1020 refused\nbind 1021 refused", "a1 lines")
            try require(facts["done"] == "", "done")
            try require(
                findings.all.count == 1 && findings.all[0].hasPrefix("vm-001:"), "\(findings.all)")
            let copy = try String(
                contentsOf: folder.appendingPathComponent("c.log"), encoding: .utf8)
            try require(copy.split(separator: "\n").count == 6, "the copy has \(copy)")
        },
        Case(name: "step output is split into lines per step") {
            let watch = ConsoleWatch(
                label: "b", copyTo: nil, findings: Findings(), log: try memoryLog())
            let steps = StepLines(watch: watch)
            steps.take(
                StepOutput(index: 2, stream: .stdout, data: Array("aviary-it-probe: node.ver".utf8))
            )
            steps.take(StepOutput(index: 3, stream: .stdout, data: Array("other\n".utf8)))
            steps.take(
                StepOutput(index: 2, stream: .stdout, data: Array("sion=v22.1.0\nrest".utf8)))
            steps.flush()
            try require(
                watch.allLines == [
                    "step 3: other", "step 2: aviary-it-probe: node.version=v22.1.0",
                    "step 2: rest",
                ],
                "\(watch.allLines)")
            try require(watch.facts["node.version"] == "v22.1.0", "facts \(watch.facts)")
        },
    ]

    // MARK: Fixtures and probe

    static let fixtureCases: [Case] = [
        Case(name: "payload steps stay under the script limit and carry the whole file") {
            var bytes = [UInt8](repeating: 0, count: 1_300_000)
            for index in bytes.indices {
                bytes[index] = UInt8(truncatingIfNeeded: index &* 2_654_435_761 >> 7)
            }
            let data = Data(bytes)
            let steps = ProbeKit.payloadSteps(
                name: "t", data: data, to: "/usr/local/libexec/t", mode: "0755")
            try require(steps.count >= 4, "\(steps.count) steps")
            var joined = ""
            for step in steps.dropLast() {
                try require(step.run.utf8.count <= GuestLimits.scriptBytes, "\(step.name) too long")
                guard let open = step.run.range(of: "printf '%s' '"),
                    let close = step.run.range(
                        of: "' >>", range: open.upperBound..<step.run.endIndex)
                else { throw ScenarioFailure("\(step.name) has no piece") }
                joined += step.run[open.upperBound..<close.lowerBound]
            }
            try require(joined == data.base64EncodedString(), "the pieces do not join to the file")
            try require(steps.last!.run.contains(ContentHash.sha256Hex(data)), "no SHA-256 check")
            try require(Set(steps.map(\.name)).count == steps.count, "step names repeat")
        },
        Case(name: "a payload of 4 MiB fits the step limits of the guest protocol") {
            // The script limit is 128 KiB; a piece leaves 8 KiB for the rest of its script.
            try require(
                ProbeKit.chunkCharacters == 122_880, "\(ProbeKit.chunkCharacters) characters")
            let data = Data(repeating: 0x5A, count: 4 << 20)
            let steps = ProbeKit.payloadSteps(
                name: String(repeating: "n", count: 64), data: data,
                to: "/usr/local/libexec/" + String(repeating: "p", count: 200), mode: "0755")
            // 4 MiB is 5,592,408 base64 characters: 46 pieces and the step that decodes them.
            try require(steps.count == 47, "\(steps.count) steps")
            try require(
                steps.count < GuestLimits.stepIndex.upperBound, "more steps than step numbers")
            for step in steps {
                try require(
                    step.run.utf8.count <= GuestLimits.scriptBytes,
                    "\(step.name) is \(step.run.utf8.count) bytes")
                try require(
                    step.name.utf8.count <= GuestLimits.stepNameBytes, "\(step.name) too long")
            }
        },
        Case(name: "the probe steps install the probe and its unit") {
            let repo = try RepoPaths.locate(ProcessInfo.processInfo.environment)
            let folder = repo.fixtures.appendingPathComponent("probe", isDirectory: true)
            let steps = try ProbeKit.steps(
                probeFolder: folder, projectPath: "/Users/a b/it's", payloads: [])
            try require(steps.count == 1, "\(steps.count) steps")
            let script = steps[0].run
            try require(script.contains("systemctl enable aviary-it-probe.service"), "no enable")
            try require(script.utf8.count <= GuestLimits.scriptBytes, "too long")
            let probe = try Data(contentsOf: folder.appendingPathComponent("aviary-it-probe.sh"))
            try require(
                script.contains(probe.base64EncodedString(options: [.lineLength76Characters])),
                "the probe is not embedded")
            // The project path survives the quoting: bash writes the file and reads it back.
            guard
                let line = script.split(separator: "\n").first(where: {
                    $0.hasPrefix("printf 'PROJECT_PATH")
                }),
                let redirect = line.range(of: " > /etc/aviary-it/probe.env")
            else { throw ScenarioFailure("no probe.env line") }
            let work = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: work) }
            let command =
                String(line[..<redirect.lowerBound])
                + #" > env; . ./env; printf %s "$PROJECT_PATH""#
            let result = try runCommand("/bin/bash", ["-c", command], directory: work)
            try require(result.output == "/Users/a b/it's", "read back \(result.output)")
        },
        Case(name: "every fixture file renders with no placeholder left") {
            let repo = try RepoPaths.locate(ProcessInfo.processInfo.environment)
            let folder = repo.fixtures.appendingPathComponent("projects", isDirectory: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            for name in [
                "probe", "rosetta", "no-rosetta", "no-image", "simple", "failing-step",
                "slow-step", "apt-one", "apt-two", "gi1",
            ] {
                try require(names.contains("\(name).yaml"), "\(name).yaml is missing")
                let text = try String(
                    contentsOf: folder.appendingPathComponent("\(name).yaml"), encoding: .utf8)
                let out = Fixtures.render(
                    text,
                    values: [
                        "PROJECT_ID": "it-x", "PROJECT_PATH": "/p", "VARIANT": "1", "RUN_CPUS": "2",
                    ])
                try require(out.firstMatch(of: #/@[A-Z_]+@/#) == nil, "\(name) keeps a placeholder")
                try require(out.contains("id: \"it-x\""), "\(name) has no project id")
            }
            let smoke = try String(
                contentsOf: repo.fixtures.appendingPathComponent("smoke-user-data"), encoding: .utf8
            )
            try require(
                smoke.hasPrefix("#cloud-config") && smoke.contains("__AVIARY_IMAGE_ID__"),
                "smoke seed")
            try require(
                smoke.contains("serial-getty@hvc0"), "the smoke seed does not mask the getty")
        },
        Case(name: "every fixture loads through the real configuration loader") {
            let repo = try RepoPaths.locate(ProcessInfo.processInfo.environment)
            let home = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: home) }
            let roots = IntegrationRoots(home: home)
            func load(_ fixture: String, _ id: String, _ values: [String: String] = [:]) throws
                -> LoadedProject
            {
                let staged = try Fixtures.stage(
                    fixture, as: id, values: values, roots: roots, fixtures: repo.fixtures,
                    allowUnpinned: true)
                return try Fixtures.load(staged, roots: roots)
            }
            var images: [String: EffectiveImage] = [:]
            for fixture in [
                "probe", "rosetta", "no-rosetta", "simple", "failing-step", "slow-step",
                "apt-one", "apt-two", "gi1",
            ] {
                let loaded = try load(fixture, "it-\(fixture)-00000a")
                guard let image = loaded.image else {
                    throw ScenarioFailure("\(fixture): no image")
                }
                images[fixture] = image
            }
            try require(
                try load("no-image", "it-no-image-00000b").image == nil, "no-image has an image")
            try require(images["rosetta"]?.rosetta == true, "rosetta.yaml without rosetta")
            try require(images["no-rosetta"]?.rosetta == false, "no-rosetta.yaml with rosetta")
            try require(images["apt-two"]?.aptPackages == ["tree", "pv"], "apt-two packages")
            try require(images["gi1"]?.verify.count == 3, "gi1 verify")
            try require(images["slow-step"]?.steps.last?.timeoutSeconds == 1200, "slow timeout")
            // GI-6 premise: a run key changes the configuration hash but not the image key.
            let two = try load("gi1", "it-gi1-00000c")
            let three = try load("gi1", "it-gi1-00000c", ["RUN_CPUS": "3"])
            try require(two.configHash != three.configHash, "run.vm.cpus did not change the hash")
            let digest = String(repeating: "a", count: 64)
            func key(_ image: EffectiveImage?) throws -> String {
                guard let image else { throw ScenarioFailure("no image") }
                return try ImageKey.compute(
                    ImageKey.Inputs(
                        image: image, baseImageDigest: digest, guestBinarySHA256: digest))
            }
            try require(try key(two.image) == key(three.image), "a run key changed the image key")
            let v1 = try load("simple", "it-simple-00000d")
            let v2 = try load("simple", "it-simple-00000d", ["VARIANT": "2"])
            try require(try key(v1.image) != key(v2.image), "VARIANT does not change the key")
            let unpinned = try? Fixtures.stage(
                "gi1", as: "it-gi1-00000c", values: [:], roots: roots, fixtures: repo.fixtures)
            try require(unpinned == nil, "an unpinned fixture was staged for a build")
        },
        Case(name: "the slow and failing fixtures print the markers the scenarios wait for") {
            let repo = try RepoPaths.locate(ProcessInfo.processInfo.environment)
            let slow = try String(
                contentsOf: repo.fixtures.appendingPathComponent("projects/slow-step.yaml"),
                encoding: .utf8)
            try require(slow.contains(FailuresScenario.slowMarker), "slow-step marker")
            let failing = try String(
                contentsOf: repo.fixtures.appendingPathComponent("projects/failing-step.yaml"),
                encoding: .utf8)
            try require(
                failing.contains("this step fails on purpose") && failing.contains("name: fails"),
                "failing-step")
        },
        Case(name: "the allocated size of a written file is counted") {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            try Data(repeating: 7, count: 100_000).write(to: folder.appendingPathComponent("f"))
            try require(DiskReport.allocatedBytes(folder) >= 100_000, "too small")
        },
    ]

    // MARK: Waiting

    static let waitCases: [Case] = [
        Case(name: "the runner's limit ends a wait that takes too long") {
            var threw = false
            do {
                _ = try await withLimit(.milliseconds(50), "A slow wait") {
                    try await Task.sleep(for: .seconds(5))
                    return 1
                }
            } catch let error as ScenarioFailure {
                threw = error.message.contains("longer than")
            }
            try require(threw, "no timeout")
            let value = try await withLimit(.seconds(5), "A quick wait") { 7 }
            try require(value == 7, "wrong value")
        },
        Case(name: "a console wait finds a line that comes later") {
            let watch = ConsoleWatch(
                label: "w", copyTo: nil, findings: Findings(), log: try memoryLog())
            _ = Task {
                try await Task.sleep(for: .milliseconds(300))
                watch.take(text: "aviary-it-probe: done")
            }
            let facts = try await watch.waitForProbe(limit: .seconds(5))
            try require(facts["done"] != nil, "no done")
        },
    ]
}
