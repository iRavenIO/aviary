import AviaryImages
import AviaryKit
import Darwin
import Foundation
import Synchronization

/// Plan task 32 (optional): boot timing under load. The scenario loads the Mac on purpose with
/// a CPU load generator it starts and stops, then measures the time to `hello` and the gaps
/// between heartbeats at load averages of about one and two times the CPU count. B18 and Q9
/// leave these timeouts open until M1 measures them.
struct MeasureBootScenario: Scenario {
    static let levels: [Double] = [1, 2]
    static let bootsPerLevel = 2
    static let heartbeatWatch: Duration = .seconds(60)
    /// The runner's limit for the load average to reach 90% of its target.
    static let rampLimit: Duration = .seconds(300)

    let info = ScenarioInfo(
        name: "measure-boot", task: 32, boots: true,
        summary: "Time to hello and heartbeat gaps with the Mac loaded on purpose",
        steps: [
            CommonSteps.start,
            "Reuse or build the probe image, with the load check on (a quiet Mac first)",
            "For load 1x and 2x the CPU count: start that many busy processes (/usr/bin/yes), "
                + "wait until the 1-minute load average reaches 90% of the target",
            "Turn the guard's load check off (free disk is still checked); boot 2 run VMs: time "
                + "from start() to hello, and the largest heartbeat age over 60 s",
            "Stop the load generator after each level and on any failure; turn the load check "
                + "on again",
            "Write the table of measured times to the result file and print it",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "4")

    struct Row: Sendable {
        let level: Double
        let load: Double
        let hello: Duration
        let largestHeartbeatAge: Duration
    }

    func run(_ h: Harness) async throws {
        let image = try await h.probeImage()
        try h.guardian.check(.boot, what: "measure-boot before load")
        let cpus = SystemLoad().cpuCount
        var rows: [Row] = []
        for level in Self.levels {
            let generator = LoadGenerator(count: Int((level * Double(cpus)).rounded()))
            h.guardian.setLoadCheck(false)
            do {
                try generator.start()
                let target = level * Double(cpus)
                let reached = try await Self.waitForLoad(atLeast: 0.9 * target)
                h.log.event("load-level", ["level": .double(level), "load1": .double(reached)])
                for number in 1...Self.bootsPerLevel {
                    let row = try await h.withRun(image, label: "measure-\(Int(level))x-\(number)")
                    { run in
                        let (_, hello) = try await h.waitForHello(run)
                        var largest: Duration = .zero
                        let end = ContinuousClock.now + Self.heartbeatWatch
                        while ContinuousClock.now < end {
                            if let age = await run.vm.channels.heartbeatAge(), age > largest {
                                largest = age
                            }
                            try await Task.sleep(for: .milliseconds(250))
                        }
                        return Row(
                            level: level, load: SystemLoad().oneMinuteLoad() ?? -1, hello: hello,
                            largestHeartbeatAge: largest)
                    }
                    h.log.event(
                        "measurement",
                        [
                            "level": .double(row.level), "load1": .double(row.load),
                            "helloSeconds": .seconds(row.hello),
                            "largestHeartbeatAgeSeconds": .seconds(row.largestHeartbeatAge),
                        ])
                    rows.append(row)
                }
            } catch {
                generator.stop()
                h.guardian.setLoadCheck(true)
                throw error
            }
            generator.stop()
            h.guardian.setLoadCheck(true)
        }
        print("Load  load1   hello s  largest heartbeat age s")
        for row in rows {
            print(
                String(
                    format: "%.0fx    %5.2f   %7.2f  %7.2f", row.level, row.load,
                    row.hello.secondsValue, row.largestHeartbeatAge.secondsValue))
        }
    }

    static func waitForLoad(atLeast target: Double) async throws -> Double {
        try await withLimit(rampLimit, "The load ramp to \(target)") {
            while true {
                if let load = SystemLoad().oneMinuteLoad(), load >= target { return load }
                try await Task.sleep(for: .seconds(5))
            }
        }
    }
}

/// Busy processes that load the CPUs. Stopped by `stop()`, and killed with the runner if it
/// dies, since each is in the runner's process group.
final class LoadGenerator: Sendable {
    let count: Int
    private let processes = Mutex<[Process]>([])

    init(count: Int) {
        self.count = max(1, count)
    }

    func start() throws {
        for _ in 0..<count {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                stop()
                throw ScenarioFailure("The load generator could not start: \(error)")
            }
            processes.withLock { $0.append(process) }
        }
    }

    func stop() {
        let all = processes.withLock { list -> [Process] in
            defer { list = [] }
            return list
        }
        for process in all where process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }
}
