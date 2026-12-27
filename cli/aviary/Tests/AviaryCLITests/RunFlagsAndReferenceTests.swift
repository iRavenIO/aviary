import ArgumentParser
import AviaryKit
import Foundation
import Testing

@testable import aviary

/// One command of the parser's own dump of the tree (`--experimental-dump-help`).
private struct DumpedCommand {
    var path: [String]
    /// Each argument: its short and long names, whether it is shown, and its help.
    var arguments: [(shorts: [String], longs: [String], shown: Bool, help: String)]
}

/// The whole command tree as the parser describes it, root first.
private func dumpedTree() throws -> [DumpedCommand] {
    var message = ""
    do {
        _ = try AviaryCommand.parseAsRoot(["--experimental-dump-help"])
    } catch {
        message = AviaryCommand.fullMessage(for: error)
    }
    let object = try JSONSerialization.jsonObject(with: Data(message.utf8))
    let root = try #require((object as? [String: Any])?["command"] as? [String: Any])
    var found: [DumpedCommand] = []
    func walk(_ node: [String: Any], path: [String]) {
        let arguments = (node["arguments"] as? [[String: Any]] ?? []).map { argument in
            let names = argument["names"] as? [[String: Any]] ?? []
            func named(_ kind: String) -> [String] {
                names.filter { ($0["kind"] as? String) == kind }.compactMap {
                    $0["name"] as? String
                }
            }
            return (
                shorts: named("short"), longs: named("long"),
                shown: argument["shouldDisplay"] as? Bool ?? true,
                help: argument["abstract"] as? String ?? ""
            )
        }
        found.append(DumpedCommand(path: path, arguments: arguments))
        // `aviary help` is the parser's own command, not one of the tree's; it is left out.
        for sub in node["subcommands"] as? [[String: Any]] ?? []
        where !(path.isEmpty && sub["commandName"] as? String == "help") {
            walk(sub, path: path + [sub["commandName"] as? String ?? "?"])
        }
    }
    walk(root, path: [])
    return found
}

@Suite(.serialized) struct RunFlagsTests {
    private func request(_ words: [String], world: RunWorld) throws -> StartRunRequest {
        let run = try #require(try AviaryCommand.parseAsRoot(["run"] + words) as? RunCommand)
        #expect(run.refusal() == nil)
        #expect(run.volumeRefusal(in: world.context) == nil)
        return run.makeRequest(context: world.context, services: world.services())
    }

    @Test func eachShortFormGivesTheSameRequestAsItsLongForm() throws {
        let world = try RunWorld()
        let pairs: [(short: [String], long: [String])] = [
            (["-a", "claude-code"], ["--agent", "claude-code"]),
            (["-P", "strict"], ["--profile", "strict"]),
            (["-n", "open"], ["--net", "open"]),
            (["-A", "a.com", "-A", "b.com:443"], ["--allow", "a.com", "--allow", "b.com:443"]),
            (["-V", "large"], ["--vm", "large"]),
            (["-c", "4"], ["--cpus", "4"]),
            (["-m", "8GB"], ["--memory", "8GB"]),
            (["-v", "/tmp/a", "-v", "rel"], ["--volume", "/tmp/a", "--volume", "rel"]),
            (["-M", "opus"], ["--model", "opus"]),
            (["-e", "high"], ["--effort", "high"]),
            (["-i"], ["--interactive"]),
            (["-p", "3000", "-p", "8080:3000"], ["--port", "3000", "--port", "8080:3000"]),
            (["-D", "a.com", "-D", "*.b.com"], ["--deny", "a.com", "--deny", "*.b.com"]),
            (
                ["-b", "203.0.113.7", "-b", "2001:db8::/32"],
                ["--block", "203.0.113.7", "--block", "2001:db8::/32"]
            ),
            (["-C", "KP", "-C", "IR"], ["--block-country", "KP", "--block-country", "IR"]),
            (["-C", "none"], ["--block-country", "none"]),
            (["-B", "a.com", "-B", "*.b.com"], ["--bypass", "a.com", "--bypass", "*.b.com"]),
        ]
        for pair in pairs {
            #expect(try request(pair.short, world: world) == request(pair.long, world: world))
            let plain = try request([], world: world)
            if pair.short != ["-a", "claude-code"], pair.short != ["-i"] {
                #expect(try request(pair.short, world: world) != plain, "\(pair.short)")
            }
        }
    }

    @Test func theNewOptionsReachTheRequest() throws {
        let world = try RunWorld()
        let made = try request(
            ["-c", "6", "-m", "512 MB", "-v", "~/data", "-v", "rel/x", "-M", "opus", "-e", "high"],
            world: world)
        #expect(made.cpus == 6)
        #expect(made.memory == "512 MB")
        #expect(made.volumes == [world.home + "/data", world.working + "/rel/x"])
        #expect(made.model == "opus")
        #expect(made.effort == "high")
        let plain = try request([], world: world)
        #expect(plain.cpus == nil && plain.memory == nil && plain.volumes == nil)
        #expect(plain.model == nil && plain.effort == nil)
    }

    @Test func badCpusMemoryModelAndEffortAreRefusedWithAPlainMessage() throws {
        let cases: [([String], String)] = [
            (["--cpus", "0"], "--cpus must be a whole number from 1 to 256"),
            (["--cpus", "257"], "--cpus must be a whole number"),
            (["--cpus", "two"], "--cpus must be a whole number"),
            (["--cpus=-1"], "--cpus must be a whole number"),
            (["--memory", "8"], "--memory must be a whole number and MB or GB"),
            (["--memory", "8gb"], "--memory must be"),
            (["--memory", "08GB"], "--memory must be"),
            (["--memory", "1.5GB"], "--memory must be"),
            (["--model=-x"], "--model must be"),
            (["--model", "a b"], "--model must be"),
            (["--effort", String(repeating: "h", count: 65)], "--effort must be"),
        ]
        for (words, text) in cases {
            let run = try #require(try AviaryCommand.parseAsRoot(["run"] + words) as? RunCommand)
            let refusal = try #require(run.refusal(), "\(words)")
            #expect(refusal.hasPrefix(text), "\(refusal)")
        }
    }

    @Test func badVolumesAreRefused() throws {
        let world = try RunWorld()
        for path in ["/", "", "/a\u{1}b", "/" + String(repeating: "x", count: 1100)] {
            let run = try #require(
                try AviaryCommand.parseAsRoot(["run", "--volume", path]) as? RunCommand)
            let refusal = try #require(run.volumeRefusal(in: world.context), "\(path)")
            #expect(refusal.contains("is not a usable folder path"))
        }
    }

    @Test func nineVolumesAreRefusedAndEightPass() throws {
        let eight = (1...8).flatMap { ["-v", "/tmp/v\($0)"] }
        let run8 = try #require(try AviaryCommand.parseAsRoot(["run"] + eight) as? RunCommand)
        #expect(run8.refusal() == nil)
        let nine = eight + ["-v", "/tmp/v9"]
        let run9 = try #require(try AviaryCommand.parseAsRoot(["run"] + nine) as? RunCommand)
        #expect(run9.refusal() == "--volume can be given at most 8 times, not 9")
    }

    @Test func aRefusedOptionStopsTheRunBeforeTheDaemon() async throws {
        let world = try RunWorld()
        let status = try await world.run(["run", "--cpus", "0", "--"])
        #expect(status == ExitStatus.usage)
        #expect(world.stderr.contains("--cpus must be"))
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func theAgentFormRefusesAShortAgentToo() {
        let catalog = AgentCatalog(ids: ["claude-code"])
        for word in ["-a", "-ia"] {
            guard
                case .refused = AgentForm.rewrite(
                    ["claude-code", "run", word, "x"], catalog: catalog)
            else {
                Issue.record("\(word) was not refused")
                continue
            }
        }
        #expect(
            AgentForm.rewrite(["claude-code", "run", "-i", "-M", "opus"], catalog: catalog)
                == .rewritten(["run", "--agent", "claude-code", "-i", "-M", "opus"]))
    }

    @Test func promptHasNoShortFormAndPIsThePort() throws {
        let tree = try dumpedTree()
        let run = try #require(tree.first { $0.path == ["run"] })
        let port = try #require(run.arguments.first { $0.shorts.contains("p") })
        #expect(port.longs == ["port"])
        let prompt = try #require(run.arguments.first { $0.longs.contains("prompt") })
        #expect(prompt.shorts.isEmpty)
    }

    @Test func theWave13ShortFormsBelongToTheirOptions() throws {
        let run = try #require(try dumpedTree().first { $0.path == ["run"] })
        let expected: [String: String] = [
            "p": "port", "D": "deny", "b": "block", "C": "block-country", "B": "bypass",
        ]
        for (short, long) in expected {
            let argument = try #require(
                run.arguments.first { $0.shorts.contains(short) }, "\(short)")
            #expect(argument.longs == [long])
        }
    }

    @Test func theFirewallPortAndBypassOptionsReachTheRequest() throws {
        let world = try RunWorld()
        let made = try request(
            [
                "-p", "3000", "--port", "8080:3000", "-D", "a.com", "--deny", "*.b.com", "-b",
                "203.0.113.7", "--block", "2001:db8::/32", "-C", "KP", "--block-country", "IR",
                "-B", "c.com", "--bypass", "*.d.com",
            ], world: world)
        #expect(made.ports == ["3000", "8080:3000"])
        #expect(made.deny == ["a.com", "*.b.com"])
        #expect(made.blockAddresses == ["203.0.113.7", "2001:db8::/32"])
        #expect(made.blockCountries == ["KP", "IR"])
        #expect(made.bypass == ["c.com", "*.d.com"])
        let plain = try request([], world: world)
        #expect(plain.ports == nil && plain.deny == nil && plain.blockAddresses == nil)
        #expect(plain.blockCountries == nil && plain.bypass == nil)
    }

    @Test func blockCountryNoneSendsAnEmptyList() throws {
        let world = try RunWorld()
        #expect(try request(["--block-country", "none"], world: world).blockCountries == [])
        #expect(try request(["-C", "none"], world: world).blockCountries == [])
        let mixed = try #require(
            try AviaryCommand.parseAsRoot(["run", "-C", "none", "-C", "KP"]) as? RunCommand)
        #expect(mixed.refusal() == "--block-country none must be given alone")
    }

    @Test func tooManyPortsOrBlockedAddressesAreRefused() throws {
        let sixteen = (1...16).flatMap { ["-p", "\(3000 + $0)"] }
        let run16 = try #require(try AviaryCommand.parseAsRoot(["run"] + sixteen) as? RunCommand)
        #expect(run16.refusal() == nil)
        let run17 = try #require(
            try AviaryCommand.parseAsRoot(["run"] + sixteen + ["-p", "4000"]) as? RunCommand)
        #expect(run17.refusal() == "--port can be given at most 16 times, not 17")
        let many = (0...256).flatMap { ["-b", "203.0.113.\($0 % 256)"] }
        let runMany = try #require(try AviaryCommand.parseAsRoot(["run"] + many) as? RunCommand)
        #expect(runMany.refusal() == "--block can be given at most 256 times, not 257")
    }

    @Test func theDaemonsRefusalOfAPortIsShownAsItIs() async throws {
        let world = try RunWorld()
        let text = "run.ports entry 1 \"80\": the Mac port must be 1024 or above."
        world.daemon.state.withLock { $0.startError = AviaryError(.configInvalid, message: text) }
        let status = try await world.run(["run", "-i", "-p", "80", "--"])
        #expect(status == 78)
        #expect(world.stderr.contains(text))
        let sent = world.daemon.state.withLock { $0.requests.last }
        #expect(sent?.ports == ["80"])
    }

    @Test func noTwoOptionsOfACommandShareAName() throws {
        let tree = try dumpedTree()
        #expect(tree.count > 20)
        for command in tree {
            let shorts = command.arguments.flatMap(\.shorts)
            let longs = command.arguments.flatMap(\.longs)
            #expect(Set(shorts).count == shorts.count, "\(command.path): \(shorts)")
            #expect(Set(longs).count == longs.count, "\(command.path): \(longs)")
        }
    }

    @Test func everyShownOptionAndArgumentHasAHelpText() throws {
        for command in try dumpedTree() {
            for argument in command.arguments where argument.shown {
                #expect(
                    !argument.help.isEmpty,
                    "\(command.path) \(argument.longs) has no help")
                #expect(!argument.help.contains("\u{2014}"))
            }
        }
    }
}

@Suite(.serialized) struct SettingsCommandTests {
    private func perform(_ words: [String], world: RunWorld) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["settings"] + words)
        let services = world.services()
        switch command {
        case let list as SettingsCommand.List:
            return await list.perform(in: world.context, services: services)
        case let set as SettingsCommand.Set:
            return await set.perform(in: world.context, services: services)
        case let unset as SettingsCommand.Unset:
            return await unset.perform(in: world.context, services: services)
        default:
            Issue.record("not a settings command")
            return -1
        }
    }

    private func rows() -> [RunSettingRow] {
        [
            RunSettingRow(key: "run.vm.cpus", value: "4", level: .project, savable: true),
            RunSettingRow(
                key: "run.network.allow", value: "a.com, b.com", values: ["a.com", "b.com"],
                level: .global),
            RunSettingRow(key: "run.agent.model", level: .default, savable: true),
            RunSettingRow(key: "run.image.version", value: "3\u{1B}[2J", level: .run),
        ]
    }

    @Test func listPrintsTheRowsAsATable() async throws {
        let world = try RunWorld()
        world.daemon.settings.withLock { $0.rows["r1"] = rows() }
        let status = try await perform(["r1"], world: world)
        #expect(status == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(lines.first?.hasPrefix("KEY") == true)
        #expect(
            lines.contains {
                $0.contains("run.vm.cpus") && $0.contains("Project") && $0.hasSuffix("yes")
            })
        #expect(
            lines.contains {
                $0.contains("a.com, b.com") && $0.contains("Global") && $0.hasSuffix("no")
            })
        #expect(lines.contains { $0.contains("run.agent.model") && $0.contains(" - ") })
        #expect(lines.contains { $0.contains("This run") })
        #expect(!world.stdout.contains("\u{1B}"))
        #expect(world.daemon.settings.withLock { $0.asked } == [RunSettingsRequest(runId: "r1")])
    }

    @Test func listPrintsJSON() async throws {
        let world = try RunWorld()
        world.daemon.settings.withLock { $0.rows["r1"] = rows() }
        let status = try await perform(["list", "r1", "--json"], world: world)
        #expect(status == 0)
        let decoded = try JSONDecoder().decode(
            [RunSettingRow].self, from: Data(world.stdout.utf8))
        #expect(decoded == rows())
    }

    @Test func listOfAnUnknownRunShowsTheDaemonsAnswer() async throws {
        let world = try RunWorld()
        let status = try await perform(["list", "nope"], world: world)
        #expect(status == ExitStatus.usage)
        #expect(world.stderr.contains("No such run."))
    }

    @Test func setSendsOneValueAndAShortKeyIsMadeFull() async throws {
        let world = try RunWorld()
        let status = try await perform(["set", "r1", "vm.cpus", "6"], world: world)
        #expect(status == 0)
        #expect(
            world.daemon.settings.withLock { $0.saved }
                == [SetProjectSettingRequest(runId: "r1", key: "run.vm.cpus", value: "6")])
        #expect(world.stdout.contains("Saved run.vm.cpus = 6 for the project."))
    }

    @Test func setOfVolumesSendsAbsolutePaths() async throws {
        let world = try RunWorld()
        let status = try await perform(
            ["set", "r1", "run.filesystem.volumes", "/data", "~/x", "rel"], world: world)
        #expect(status == 0)
        let saved = world.daemon.settings.withLock { $0.saved.first }
        #expect(saved?.values == ["/data", world.home + "/x", world.working + "/rel"])
        #expect(saved?.value == nil)
    }

    @Test func aScalarKeyWithTwoValuesIsRefusedBeforeTheDaemon() async throws {
        let world = try RunWorld()
        let status = try await perform(["set", "r1", "vm.cpus", "4", "5"], world: world)
        #expect(status == ExitStatus.usage)
        #expect(world.stderr.contains("run.vm.cpus takes one value, not 2"))
        #expect(world.daemon.settings.withLock { $0.saved.isEmpty })
    }

    @Test func unsetSendsNoValue() async throws {
        let world = try RunWorld()
        let status = try await perform(["unset", "r1", "agent.model"], world: world)
        #expect(status == 0)
        #expect(
            world.daemon.settings.withLock { $0.saved }
                == [SetProjectSettingRequest(runId: "r1", key: "run.agent.model")])
        #expect(world.stdout.contains("Removed run.agent.model from the project file."))
    }

    @Test func setOfTheWave13ListKeysSendsEveryValue() async throws {
        let cases: [(key: String, full: String, values: [String])] = [
            ("ports", "run.ports", ["3000", "8080:3000"]),
            ("network.deny", "run.network.deny", ["a.com", "*.b.com"]),
            (
                "network.blockAddresses", "run.network.blockAddresses",
                ["203.0.113.7", "10.0.0.0/8"]
            ),
            ("run.network.blockCountries", "run.network.blockCountries", ["KP", "IR"]),
            ("network.tlsPassthrough", "run.network.tlsPassthrough", ["c.com"]),
        ]
        for item in cases {
            let world = try RunWorld()
            let status = try await perform(["set", "r1", item.key] + item.values, world: world)
            #expect(status == 0, "\(item.key)")
            #expect(
                world.daemon.settings.withLock { $0.saved }
                    == [SetProjectSettingRequest(runId: "r1", key: item.full, values: item.values)])
            #expect(world.stdout.contains(item.values.joined(separator: ", ")))
        }
    }

    @Test func setOfBlockCountriesNoneSavesAnEmptyList() async throws {
        let world = try RunWorld()
        let status = try await perform(
            ["set", "r1", "network.blockCountries", "none"], world: world)
        #expect(status == 0)
        #expect(
            world.daemon.settings.withLock { $0.saved }
                == [
                    SetProjectSettingRequest(
                        runId: "r1", key: "run.network.blockCountries", values: [])
                ])
        #expect(world.stdout.contains("Saved run.network.blockCountries = (empty list)"))
        let mixed = try RunWorld()
        let refused = try await perform(
            ["set", "r1", "network.blockCountries", "none", "KP"], world: mixed)
        #expect(refused == ExitStatus.usage)
        #expect(mixed.stderr.contains("none must be the only value of run.network.blockCountries"))
        #expect(mixed.daemon.settings.withLock { $0.saved.isEmpty })
    }

    @Test func noneIsAPlainValueForOtherListKeys() async throws {
        let world = try RunWorld()
        _ = try await perform(["set", "r1", "network.deny", "none"], world: world)
        #expect(world.daemon.settings.withLock { $0.saved.first?.values } == ["none"])
    }

    @Test func unsetOfTheWave13KeysSendsNoValue() async throws {
        for key in [
            "ports", "network.deny", "network.blockAddresses", "network.blockCountries",
            "network.tlsPassthrough",
        ] {
            let world = try RunWorld()
            let status = try await perform(["unset", "r1", key], world: world)
            #expect(status == 0)
            #expect(
                world.daemon.settings.withLock { $0.saved }
                    == [SetProjectSettingRequest(runId: "r1", key: "run." + key)])
        }
    }

    @Test func listShowsAnEmptyListApartFromNoValue() async throws {
        let world = try RunWorld()
        world.daemon.settings.withLock {
            $0.rows["r1"] = [
                RunSettingRow(
                    key: "run.network.blockCountries", value: "", values: [], level: .project,
                    savable: true),
                RunSettingRow(
                    key: "run.ports", value: "8080:3000", values: ["8080:3000"], level: .run,
                    savable: true),
            ]
        }
        #expect(try await perform(["r1"], world: world) == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(
            lines.contains {
                $0.contains("run.network.blockCountries") && $0.contains("(empty list)")
            })
        #expect(lines.contains { $0.contains("run.ports") && $0.contains("8080:3000") })
    }

    @Test func theDaemonsRefusalIsShownAsItIs() async throws {
        let world = try RunWorld()
        let text = "This setting cannot be saved for the project."
        world.daemon.settings.withLock { $0.saveError = AviaryError(.configInvalid, message: text) }
        let status = try await perform(["set", "r1", "run.image.version", "4"], world: world)
        #expect(status == 78)
        #expect(world.stderr.contains(text))
        #expect(world.stdout.isEmpty)
    }
}

@Suite struct CLIReferenceTests {
    @Test func theReferenceCoversEveryCommandAndEveryOption() throws {
        let text = CLIReference.text
        let sections = text.components(separatedBy: "\n## ").dropFirst()
        var byTitle: [String: String] = [:]
        for section in sections {
            let title = String(section.prefix { $0 != "\n" })
            byTitle[title] = section
        }
        for command in try dumpedTree() {
            let title = (["aviary"] + command.path).joined(separator: " ")
            let section = try #require(byTitle[title], "no section for \(title)")
            #expect(section.contains("USAGE: "), "\(title)")
            for argument in command.arguments where argument.shown {
                for long in argument.longs {
                    #expect(section.contains("--" + long), "\(title) misses --\(long)")
                }
                for short in argument.shorts {
                    #expect(section.contains("-" + short + ","), "\(title) misses -\(short)")
                }
            }
        }
    }

    @Test func oneCommandPrintsItAndTheCommandsBelowIt() async throws {
        let world = try RunWorld()
        let one = try #require(
            try AviaryCommand.parseAsRoot(["reference", "settings"]) as? ReferenceCommand)
        let status = await one.perform(in: world.context)
        #expect(status == 0)
        #expect(world.stdout.contains("## aviary settings\n"))
        #expect(world.stdout.contains("## aviary settings unset\n"))
        #expect(!world.stdout.contains("## aviary run\n"))
        let other = try RunWorld()
        let none = try #require(
            try AviaryCommand.parseAsRoot(["reference", "nope"]) as? ReferenceCommand)
        #expect(await none.perform(in: other.context) == 64)
    }

    @Test func theRunSectionNamesTheWave13OptionsAndTheirLimits() throws {
        let text = CLIReference.text
        let start = try #require(text.range(of: "## aviary run\n"))
        let section =
            String(text[start.upperBound...].prefix { _ in true })
            .components(separatedBy: "\n## ").first ?? ""
        for name in [
            "-p, --port <[macPort:]guestPort>", "-D, --deny <host-pattern>",
            "-b, --block <address>",
            "-C, --block-country <code>", "-B, --bypass <host-pattern>",
        ] {
            #expect(section.contains(name), "\(name)")
        }
        let flat = section.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for words in [
            "127.0.0.1 and ::1 only", "1024 or above", "at most 16", "recorded or inspected",
            "every process on the Mac", "none alone blocks no country", "updated monthly",
            "Default: the configured list, else KP", "Port 443 only", "nothing is injected",
            "--deny and the firewall win",
        ] {
            #expect(flat.contains(words), "\(words)")
        }
    }

    @Test func theTextIsStable() {
        #expect(CLIReference.text == CLIReference.text)
        #expect(!CLIReference.text.contains("\u{1B}"))
        #expect(!CLIReference.text.contains("\u{2014}"))
    }

    @Test func theCheckedInFileIsUpToDate() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("docs/cli-reference.md")
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(saved == CLIReference.text + "\n", "run make cli-reference")
    }
}
