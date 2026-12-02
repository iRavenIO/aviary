import Foundation

/// The command line of `aviary-integration`.
///
/// Exit codes: 0 passed, 1 a scenario failed, 64 refused or a wrong command line (the
/// refusal without `AVIARY_ALLOW_VM=1` is 64, as task 1's placeholder was).
enum RunnerCommand {
    static let usage = """
        usage: aviary-integration <scenario>
               aviary-integration --list
               aviary-integration --dry-run <scenario>|all
               aviary-integration --self-test
        Scenarios that boot VMs refuse to start unless \(VMGate.variable)=1 is set.
        """

    static func main(_ arguments: [String], environment: [String: String], home: URL) async
        -> Int32
    {
        guard let first = arguments.first else {
            printError(usage)
            return 64
        }
        switch first {
        case "-h", "--help":
            print(usage)
            return 0
        case "--list":
            print(Catalog.listing())
            return 0
        case "--dry-run":
            return dryRun(Array(arguments.dropFirst()), environment: environment, home: home)
        case "--self-test":
            return await SelfTest.run(home: home)
        case ChildBuild.command:
            return await ChildBuild.main(Array(arguments.dropFirst()), environment: environment)
        default:
            guard arguments.count == 1 else {
                printError(usage)
                return 64
            }
            return await run(first, environment: environment, home: home)
        }
    }

    static func dryRun(_ names: [String], environment: [String: String], home: URL) -> Int32 {
        guard names.count == 1 else {
            printError(usage)
            return 64
        }
        let chosen: [any Scenario]
        if names[0] == "all" {
            chosen = Catalog.all
        } else if let scenario = Catalog.find(names[0]) {
            chosen = [scenario]
        } else {
            printError("aviary-integration: no scenario \"\(names[0])\"\n\(Catalog.listing())")
            return 64
        }
        let roots = IntegrationRoots(home: home)
        let texts = chosen.map {
            Catalog.dryRun(
                $0.info, roots: roots, environment: environment, load: SystemLoad(),
                disk: SystemDisk())
        }
        print(texts.joined(separator: "\n\n"))
        print("\nDry run: nothing was created and no VM was booted.")
        return 0
    }

    static func run(_ name: String, environment: [String: String], home: URL) async -> Int32 {
        guard let scenario = Catalog.find(name) else {
            printError("aviary-integration: no scenario \"\(name)\"\n\(Catalog.listing())")
            return 64
        }
        if let refusal = VMGate.refusal(for: scenario.info, environment: environment) {
            printError(refusal)
            return 64
        }
        if let hosted = scenario as? any HostScenario {
            return await runHosted(hosted, environment: environment, home: home)
        }
        if scenario.info.boots == false {
            return await runStandalone(scenario.info, home: home)
        }
        let harness: Harness
        do {
            harness = try await Harness.open(
                info: scenario.info, environment: environment, home: home)
        } catch {
            printError("\(name): could not start: \(error)")
            return 1
        }
        var failure: (any Error)?
        do {
            try await scenario.run(harness)
        } catch {
            failure = error
        }
        return await harness.finish(failure)
    }

    /// The scenario that boots nothing: no database, no guest binary, only the roots of R3.
    static func runStandalone(_ info: ScenarioInfo, home: URL) async -> Int32 {
        let roots = IntegrationRoots(home: home)
        if let refusal = roots.refusal() {
            printError(refusal)
            return 64
        }
        do {
            for url in [roots.root, roots.results, roots.work] {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
            let file = roots.results.appendingPathComponent(
                "\(info.name)-\(UUID().uuidString.lowercased()).jsonl")
            let log = try ResultLog(scenario: info.name, file: file)
            defer { log.close() }
            do {
                try ConfigValidateScenario.validateAll(work: roots.work, log: log)
            } catch {
                log.event("end", ["passed": false, "problems": .list([String(describing: error)])])
                printError("\(info.name): FAILED\n  - \(error)\nResult file: \(file.path)")
                return 1
            }
            log.event("end", ["passed": true])
            print("\(info.name): passed\nResult file: \(file.path)")
            return 0
        } catch {
            printError("\(info.name): could not start: \(error)")
            return 1
        }
    }
}
