import AviaryKit
import AviaryVM
import Darwin
import Foundation
import Synchronization

// The runner's guards: the VM gate (ruling R2), the roots (ruling R3), and the checks before
// every build and boot (ADR 0007 free disk; load average at most the CPU count, plan task 20).

// MARK: VM gate

/// Ruling R2: nothing boots a VM unless `AVIARY_ALLOW_VM=1` is set.
enum VMGate {
    static let variable = "AVIARY_ALLOW_VM"

    /// The refusal for `scenario`, or nil when it may run. A scenario that boots nothing (the
    /// configuration validation) needs no gate: validating a configuration starts no VM.
    static func refusal(for scenario: ScenarioInfo, environment: [String: String]) -> String? {
        guard scenario.boots else { return nil }
        guard environment[variable] == "1" else {
            return "aviary-integration: refusing to run \(scenario.name), which boots VMs; "
                + "set \(variable)=1 to boot VMs"
        }
        return nil
    }
}

// MARK: Roots

/// Ruling R3: integration runs use `~/Library/Caches/aviary-m1/` as data root and as
/// configuration root, never the real folders.
struct IntegrationRoots: Sendable, Equatable {
    static let rootName = "aviary-m1"
    /// The project folders on the Mac live beside the root, not inside it: a project path inside
    /// the data folder or the configuration folder is refused (spec 9.13).
    static let projectsName = "aviary-m1-projects"

    let home: URL
    /// `~/Library/Caches/aviary-m1/`: the data folder and the configuration root.
    let root: URL
    /// `~/Library/Caches/aviary-m1-projects/`: the project folders the fixtures name.
    let projects: URL

    init(home: URL) {
        self.home = home.standardizedFileURL
        let caches = self.home.appendingPathComponent("Library/Caches", isDirectory: true)
        root = caches.appendingPathComponent(Self.rootName, isDirectory: true)
        projects = caches.appendingPathComponent(Self.projectsName, isDirectory: true)
    }

    /// `results/`: one JSON lines file per run, and copies of the console of each VM.
    var results: URL { root.appendingPathComponent("results", isDirectory: true) }
    /// `work/`: files a scenario makes and deletes again (seeds, test programs, staging).
    var work: URL { root.appendingPathComponent("work", isDirectory: true) }

    /// The real folders no integration run may touch (handover section 14).
    var forbidden: [URL] {
        [
            home.appendingPathComponent(".aviary", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/Aviary", isDirectory: true),
        ]
    }

    /// What the real folders hold now: one line per entry (path, kind, size, change time), or
    /// "absent" for a folder that does not exist. Nothing is read from inside a file and no link
    /// is followed. The run compares the list before and after a scenario: a folder that was
    /// there at the start (the person's own shims in `~/.aviary/bin`) is not a fault, a change
    /// to it is.
    func forbiddenSnapshot() -> [String: [String]] {
        var result: [String: [String]] = [:]
        let fm = FileManager.default
        for real in forbidden {
            guard fm.fileExists(atPath: real.path) else {
                result[real.path] = ["absent"]
                continue
            }
            var lines: [String] = []
            let walker = fm.enumerator(atPath: real.path)
            while let name = walker?.nextObject() as? String {
                let attributes = try? fm.attributesOfItem(atPath: real.path + "/" + name)
                let kind = (attributes?[.type] as? FileAttributeType)?.rawValue ?? "?"
                let size = (attributes?[.size] as? NSNumber)?.intValue ?? -1
                let time = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                lines.append("\(name)|\(kind)|\(size)|\(time)")
            }
            result[real.path] = lines.sorted()
        }
        return result
    }

    /// Nil when every root is clear of the real folders.
    func refusal() -> String? {
        for url in [root, projects] {
            for real in forbidden where Self.isInside(url, real) || Self.isInside(real, url) {
                return "The integration root \(url.path) overlaps the real folder \(real.path)."
            }
        }
        return nil
    }

    static func isInside(_ path: URL, _ folder: URL) -> Bool {
        let inner = path.standardizedFileURL.path
        let outer = folder.standardizedFileURL.path
        return inner == outer || inner.hasPrefix(outer.hasSuffix("/") ? outer : outer + "/")
    }
}

// MARK: Sources

/// The 1-minute load average and the CPU count. Injected so the self test can fake them.
protocol LoadSource: Sendable {
    /// Nil when the system does not answer.
    func oneMinuteLoad() -> Double?
    var cpuCount: Int { get }
}

struct SystemLoad: LoadSource {
    func oneMinuteLoad() -> Double? {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) >= 1 ? loads[0] : nil
    }

    var cpuCount: Int { ProcessInfo.processInfo.activeProcessorCount }
}

/// Free space of the volume of a folder. Injected so the self test can fake it.
protocol DiskSource: Sendable {
    func freeBytes(at folder: URL) throws -> UInt64
}

struct SystemDisk: DiskSource {
    /// Measures at the nearest folder that exists, so a dry run before the first run works.
    func freeBytes(at folder: URL) throws -> UInt64 {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
            url = url.deletingLastPathComponent()
        }
        return try FreeSpace.freeBytes(at: url)
    }
}

// MARK: Boot guard

/// What a guard checks before.
enum GuardPoint: String, Sendable {
    /// Before a build: ADR 0007's 13 GB, and the load.
    case build
    /// Before every VM boot, build VMs included: ADR 0007's 5 GB, and the load.
    case boot
}

/// One check of the guard, as the result file records it.
struct GuardReading: Sendable, Equatable {
    var point: GuardPoint
    var freeBytes: UInt64?
    var load: Double?
    var cpus: Int
    var loadChecked: Bool
    /// Nil when the build or boot may go on.
    var refusal: String?

    var allowed: Bool { refusal == nil }
}

/// The checks before every build and boot (plan task 20; section 9, spike 1 surprise 5: a
/// loaded Mac looks like a hung guest).
final class BootGuard: Sendable {
    let load: any LoadSource
    let disk: any DiskSource
    let folder: URL
    let log: ResultLog
    private let loadCheck = Mutex(true)

    init(load: any LoadSource, disk: any DiskSource, folder: URL, log: ResultLog) {
        self.load = load
        self.disk = disk
        self.folder = folder
        self.log = log
    }

    /// Turns the load check off and on. Only `measure-boot` turns it off, after its own check,
    /// because it loads the Mac on purpose (plan task 32). Free disk is always checked.
    func setLoadCheck(_ on: Bool) {
        loadCheck.withLock { $0 = on }
        log.event("guard-load-check", ["on": .bool(on)])
    }

    /// Checks, records the reading in the result file, and throws when the guard refuses.
    @discardableResult
    func check(_ point: GuardPoint, what: String) throws -> GuardReading {
        let free: UInt64?
        var diskProblem: String?
        do {
            free = try disk.freeBytes(at: folder)
        } catch {
            free = nil
            diskProblem = "The runner could not read the free disk space: \(error)"
        }
        let reading = Self.evaluate(
            point: point, freeBytes: free, load: load.oneMinuteLoad(), cpus: load.cpuCount,
            checkLoad: loadCheck.withLock { $0 }, diskProblem: diskProblem)
        var fields: [String: ResultField] = [
            "point": .string(point.rawValue), "what": .string(what),
            "cpus": .int(Int64(reading.cpus)),
            "loadChecked": .bool(reading.loadChecked), "allowed": .bool(reading.allowed),
        ]
        if let free = reading.freeBytes { fields["freeBytes"] = .int(Int64(clamping: free)) }
        if let value = reading.load { fields["load1"] = .double(value) }
        if let refusal = reading.refusal { fields["refusal"] = .string(refusal) }
        log.event("guard", fields)
        if let refusal = reading.refusal { throw ScenarioFailure(refusal) }
        return reading
    }

    /// The decision alone, for the self test.
    static func evaluate(
        point: GuardPoint, freeBytes: UInt64?, load: Double?, cpus: Int, checkLoad: Bool,
        diskProblem: String? = nil
    ) -> GuardReading {
        var reading = GuardReading(
            point: point, freeBytes: freeBytes, load: load, cpus: cpus, loadChecked: checkLoad)
        if let diskProblem {
            reading.refusal = diskProblem
            return reading
        }
        if let freeBytes {
            do {
                switch point {
                case .build: try FreeSpace.checkBuild(freeBytes: freeBytes)
                case .boot: try FreeSpace.checkRun(freeBytes: freeBytes)
                }
            } catch {
                reading.refusal = error.message
                return reading
            }
        }
        guard checkLoad else { return reading }
        guard let load else {
            reading.refusal =
                "The runner could not read the load average, so it does not boot a VM."
            return reading
        }
        // The rule is "refuses when the load average is above the CPU count": equal is allowed.
        if load > Double(cpus) {
            reading.refusal =
                String(
                    format: "The 1-minute load average is %.2f, above the %d CPUs of this Mac. ",
                    load, cpus)
                + "A loaded Mac looks like a hung guest, so the runner does not boot a VM now. "
                + "Wait until the Mac is quieter, then run the scenario again."
        }
        return reading
    }
}
