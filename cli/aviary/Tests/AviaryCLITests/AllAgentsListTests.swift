import AviaryKit
import Foundation
import Testing

@testable import aviary

private let runA = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"
private let runB = "run_01ARZ3NDEKTSV4RRFFQ69G5FAW"
/// The injected clock: 2026-05-28 20:26:40 UTC. No test reads the wall clock.
private let fixedNow = Date(timeIntervalSince1970: 1_780_000_000)
/// 2026-05-28 20:10:00 UTC, in microseconds.
private let baseTs: EpochMicroseconds = 1_779_999_000 * 1_000_000
/// Text a VM could choose: a colour escape, a title escape ended by BEL, a line break and a
/// right-to-left override.
private let evil = "\u{1B}[31mred\u{1B}]0;pwned\u{07}\nnext\u{202E}txt"

private func event(
    _ run: String = runA, id: Int, ts: EpochMicroseconds = baseTs, kind: EventKind = .tool,
    summary: String = "ran a tool", status: EventStatus = .ok, host: String? = nil
) -> Event {
    Event(
        runId: RunID(rawValue: run)!, id: id, ts: ts, kind: kind, source: .hostGateway,
        trust: .host, summary: summary, status: status,
        attrs: host.map { .object(["host": .string($0)]) })
}

private func item(
    _ event: Event, agent: String = "claude-code", project: String = "proj", title: String? = nil
) -> AllEventsItem {
    AllEventsItem(event: event, agentId: agent, projectId: project, title: title)
}

extension RunWorld {
    /// Parses `aviary <arguments>` and runs a list command with the fixed clock and UTC.
    func list(_ arguments: [String]) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(arguments)
        let services = ListServices(
            launcher: launcher(), now: { fixedNow }, timeZone: TimeZone(identifier: "UTC")!)
        switch command {
        case let activity as ActivityCommand:
            return await activity.perform(in: context, services: services)
        case let network as NetworkCommand:
            return await network.perform(in: context, services: services)
        case let review as ReviewCommand:
            let services = ReviewServices(
                launcher: launcher(),
                open: { _ in
                    Issue.record("the list form must not open the app")
                    return false
                })
            return await review.perform(in: context, services: services)
        default:
            Issue.record("not a list command")
            return -1
        }
    }

    var allAsked: [AllEventsRequest] { daemon.allEventsFake.withLock { $0.asked } }
}

/// Fails when `text` holds anything a terminal acts on, other than the line breaks of the
/// table itself (`lines` of them).
private func expectHarmless(_ text: String, lines: Int) {
    let bad = text.unicodeScalars.filter {
        ($0.value < 0x20 && $0 != "\n") || (0x7F...0x9F).contains($0.value)
            || (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
    }
    #expect(bad.isEmpty, "unsafe characters: \(bad.map { String($0.value, radix: 16) })")
    #expect(text.split(separator: "\n", omittingEmptySubsequences: false).count == lines)
}

@Suite(.serialized) struct AllAgentsListTests {
    // MARK: aviary activity

    @Test func activityPrintsTotalsThenEventsNewestFirst() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.items = [
                item(event(id: 2, ts: baseTs + 1_000_000, summary: "read a file"), title: "Fix"),
                item(event(runB, id: 1, kind: .net, summary: "GET /"), agent: "codex"),
            ]
            $0.totals = [
                AgentTotals(
                    agentId: "claude-code", runs: 1, requests: 0, inputTokens: 1200,
                    outputTokens: 300, costUsd: 0.125),
                AgentTotals(agentId: "codex", runs: 1, requests: 1),
            ]
        }
        #expect(try await world.list(["activity"]) == 0)
        #expect(
            world.stdout == """
                AGENT        RUNS  REQUESTS  INPUT TOKENS  OUTPUT TOKENS  COST
                claude-code  1     0         1200          300            $0.12
                codex        1     1         -             -              -

                TIME                 AGENT        PROJECT  RUN                             KIND  TEXT
                2026-05-28 20:10:01  claude-code  proj     Fix                             tool  read a file
                2026-05-28 20:10:00  codex        proj     \(runB)  net   GET /

                """)
        let asked = try #require(world.allAsked.first)
        #expect(asked.limit == 50 && asked.totals && asked.from == nil && !asked.networkOnly)
    }

    @Test func activityPassesTheFiltersAndTheSinceFromTheInjectedClock() async throws {
        let world = try RunWorld()
        #expect(
            try await world.list([
                "activity", "--agent", "codex", "--project", "p1", "--since", "1h", "--limit",
                "500",
            ]) == 0)
        let asked = try #require(world.allAsked.first)
        #expect(asked.agentId == "codex" && asked.projectId == "p1" && asked.limit == 500)
        let from: EpochMicroseconds = (1_780_000_000 - 3600) * 1_000_000
        #expect(asked.from == from)
        #expect(world.stdout == "No events.\n")
    }

    @Test func activityCleansTitlesIdsAndEventText() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.items = [item(event(id: 1, summary: evil), agent: evil, project: evil, title: evil)]
            $0.totals = [AgentTotals(agentId: evil, runs: 1, requests: 0)]
        }
        #expect(try await world.list(["activity"]) == 0)
        // Two tables of two lines, a blank line between, and the final line break.
        expectHarmless(world.stdout, lines: 6)
        #expect(world.stdout.contains("red nexttxt"))
    }

    @Test func activityJsonIsValidAndKeepsTheRawValuesEscaped() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.items = [item(event(id: 7, summary: evil), title: evil)]
            $0.totals = [AgentTotals(agentId: "a", runs: 1, requests: 2, costUsd: 1.5)]
        }
        #expect(try await world.list(["activity", "--json"]) == 0)
        let out = world.stdout
        #expect(!out.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x202E })
        #expect(out.contains("\\u001b") && out.contains("\\u202e"))
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        let events = try #require(object["events"] as? [[String: Any]])
        #expect(events.first?["summary"] as? String == evil)
        #expect(events.first?["title"] as? String == evil)
        #expect(events.first?["ts"] as? Int64 == baseTs)
        #expect(object["more"] as? Bool == false)
        let totals = try #require(object["totals"] as? [[String: Any]])
        #expect(totals.first?["costUsd"] as? Double == 1.5)
    }

    @Test(arguments: [
        ["--limit", "0"], ["--limit", "-1"], ["--limit=-5"], ["--limit", "501"],
        ["--limit", "ten"], ["--limit", "99999999999999999999"],
    ])
    func activityRefusesABadLimit(_ flags: [String]) async throws {
        let world = try RunWorld()
        #expect(try await world.list(["activity"] + flags) == ExitStatus.usage)
        #expect(world.stderr == "aviary: --limit must be a whole number from 1 to 500.\n")
        #expect(world.allAsked.isEmpty)
    }

    @Test(arguments: [
        "junk", "1", "h", "1y", "-1h", "1.5h", "0h", "1 h", "\u{1B}[2J1h",
        "99999999999d", "92233720368547758070h", "\u{0663}h",
    ])
    func refusesABadSince(_ since: String) async throws {
        for command in ["activity", "network"] {
            let world = try RunWorld()
            #expect(try await world.list([command, "--since", since]) == ExitStatus.usage)
            #expect(world.stderr.hasPrefix("aviary: --since "))
            #expect(world.stderr.split(separator: "\n").count == 1)
            expectHarmless(world.stderr, lines: 2)
            #expect(world.allAsked.isEmpty)
        }
    }

    @Test func sinceUnitsAndBounds() throws {
        #expect(try ListSupport.sinceMicros("30m").get() == 1_800_000_000)
        #expect(try ListSupport.sinceMicros("24h").get() == 86_400_000_000)
        #expect(try ListSupport.sinceMicros("3650d").get() == 3650 * 86_400_000_000)
        #expect((try? ListSupport.sinceMicros("3651d").get()) == nil)
    }

    @Test func refusesAnAgentIdWithControlCharactersWithoutEchoingIt() async throws {
        let world = try RunWorld()
        #expect(try await world.list(["activity", "--agent", evil]) == ExitStatus.usage)
        #expect(world.stderr == "aviary: The agent id is not valid.\n")
        #expect(world.allAsked.isEmpty)
    }

    @Test func aDaemonErrorIsPrintedCleanAndEndsWithItsStatus() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.error = AviaryError(.internal, message: evil)
        }
        #expect(try await world.list(["activity"]) == ExitStatus.failure)
        #expect(!world.stderr.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x202E })
    }

    // MARK: aviary network

    @Test func networkCountsRequestsNotLookupsAndSortsByRequests() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.items = [
                item(event(id: 6, ts: baseTs + 5_000_000, kind: .net, host: "API.example.com")),
                item(event(id: 5, kind: .dns, host: "dns-only.example")),
                item(event(id: 4, kind: .dns, host: "api.example.com")),
                item(
                    event(runB, id: 3, kind: .blocked, status: .blocked, host: "evil.example"),
                    agent: "codex"),
                item(event(id: 2, kind: .net, host: "api.example.com"), agent: "codex"),
                item(event(id: 1, kind: .tool, host: "not-network.example")),
            ]
        }
        #expect(try await world.list(["network"]) == 0)
        #expect(
            world.stdout == """
                HOST             REQUESTS  BLOCKED  LAST                 AGENTS
                API.example.com  2         0        2026-05-28 20:10:05  claude-code, codex
                evil.example     1         1        2026-05-28 20:10:00  codex

                """)
        let asked = try #require(world.allAsked.first)
        #expect(asked.networkOnly && asked.limit == 200 && !asked.totals)
    }

    @Test func networkBlockedShowsOnlyHostsWithABlockedRequest() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.items = [
                item(event(id: 2, kind: .net, host: "ok.example")),
                item(event(id: 1, kind: .net, status: .blocked, host: "denied.example")),
            ]
        }
        #expect(try await world.list(["network", "--blocked"]) == 0)
        #expect(world.stdout.contains("denied.example"))
        #expect(!world.stdout.contains("ok.example"))
    }

    @Test func networkPagesWithTheCursorAndSaysWhenTheListWasCut() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.items = (0..<2100).map {
                item(event(id: 2100 - $0, ts: baseTs - Int64($0), kind: .net, host: "h.example"))
            }
        }
        #expect(try await world.list(["network"]) == 0)
        let asked = world.allAsked
        #expect(asked.count == 10)
        #expect(asked.first?.cursor == nil && asked.last?.cursor == "1800")
        #expect(world.stdout.contains("h.example  2000"))
        #expect(
            world.stdout.hasSuffix(
                "Only the newest 2000 network events were read; older ones are not counted. "
                    + "Narrow --since, --agent or --project to see them.\n"))
    }

    @Test func networkLimitReadsFewerEventsAndAllOfThemSaysNothing() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.items = (0..<250).map {
                item(event(id: 250 - $0, ts: baseTs - Int64($0), kind: .net, host: "h.example"))
            }
        }
        #expect(try await world.list(["network", "--limit", "250"]) == 0)
        #expect(world.allAsked.map(\.limit) == [200, 50])
        #expect(!world.stdout.contains("Only the newest"))
        let other = try RunWorld()
        #expect(try await other.list(["network", "--limit", "2001"]) == ExitStatus.usage)
        #expect(other.stderr == "aviary: --limit must be a whole number from 1 to 2000.\n")
        #expect(try await other.list(["network", "--limit", "-3"]) == ExitStatus.usage)
    }

    @Test func networkCleansHostsAndAgents() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.items = [item(event(id: 1, kind: .net, host: evil), agent: evil)]
        }
        #expect(try await world.list(["network"]) == 0)
        expectHarmless(world.stdout, lines: 3)
    }

    @Test func networkJsonIsValidAndKeepsTheRawHost() async throws {
        let world = try RunWorld()
        world.daemon.allEventsFake.withLock {
            $0.items = [item(event(id: 1, kind: .blocked, host: evil))]
        }
        #expect(try await world.list(["network", "--json"]) == 0)
        let out = world.stdout
        #expect(!out.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x202E })
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        let hosts = try #require(object["hosts"] as? [[String: Any]])
        #expect(hosts.first?["host"] as? String == evil)
        #expect(hosts.first?["blocked"] as? Int == 1)
        #expect(object["events"] as? Int == 1 && object["cut"] as? Bool == false)
    }

    @Test func jsonEscapesC1ControlsAndBidiMarks() throws {
        let text = try ListSupport.json(["k": "a\u{9B}b\u{7F}c\u{2067}d\u{200F}e\u{2028}"])
        #expect(text.unicodeScalars.allSatisfy { $0.isASCII && ($0.value >= 0x20 || $0 == "\n") })
        let back = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String]
        #expect(back?["k"] == "a\u{9B}b\u{7F}c\u{2067}d\u{200F}e\u{2028}")
    }

    // MARK: aviary review, list form

    private func run(
        _ id: String, state: RunState = .completed, ended: EpochMicroseconds, agent: String = "a",
        project: String = "p"
    ) -> RunSummary {
        RunSummary(
            id: id, projectId: project, agentId: agent, state: state, endedAt: ended, cwd: "/w",
            profile: "balanced")
    }

    private func changes(
        _ run: String, state: ChangeSetState, total: Int, created: EpochMicroseconds = 1
    ) -> ChangeSetSummary {
        ChangeSetSummary(
            changeSet: ChangeSet(
                id: "cs-\(created)", runId: RunID(rawValue: run)!, checkpointN: 1, state: state,
                stats: nil, createdAt: created),
            total: total)
    }

    @Test func reviewListsFinishedRunsWithChangesNewestFirst() async throws {
        let runC = "run_01ARZ3NDEKTSV4RRFFQ69G5FAX"
        let runD = "run_01ARZ3NDEKTSV4RRFFQ69G5FAY"
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.runs = [
                run(runA, ended: 10, agent: "claude-code", project: "web"),
                run(runB, state: .failed, ended: 30),
                run(runC, ended: 20),
                run(runD, state: .running, ended: 40),
            ]
        }
        world.daemon.changes.withLock {
            $0.sets[runA] = [
                changes(runA, state: .pending, total: 9, created: 1),
                changes(runA, state: .partial, total: 3, created: 2),
            ]
            $0.sets[runB] = [changes(runB, state: .discarded, total: 1)]
            $0.sets[runC] = [changes(runC, state: .applied, total: 0)]
            $0.sets[runD] = [changes(runD, state: .pending, total: 5)]
        }
        for arguments in [["review"], ["review", "--list"]] {
            let before = world.stdout
            #expect(try await world.list(arguments) == 0)
            #expect(
                String(world.stdout.dropFirst(before.count)) == """
                    RUN                             AGENT        PROJECT  FILES  STATE
                    \(runB)  a            p        1      Discarded
                    \(runA)  claude-code  web      3      Partly applied

                    """)
        }
        #expect(!world.daemon.changes.withLock { $0.asked }.contains(runD))
    }

    @Test func reviewListCleansTheDaemonsTextAndSaysWhatFailed() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.runs = [run(runA, ended: 1, agent: evil, project: evil), run(runB, ended: 2)]
        }
        world.daemon.changes.withLock {
            $0.sets[runA] = [changes(runA, state: .applied, total: 2)]
        }
        #expect(try await world.list(["review", "--list"]) == 0)
        expectHarmless(world.stdout, lines: 3)
        #expect(world.stdout.contains("Applied"))
        #expect(world.stderr == "aviary: could not read the changes of 1 run.\n")
    }

    @Test func reviewListTakesNoRunId() async throws {
        let world = try RunWorld()
        #expect(try await world.list(["review", runA, "--list"]) == ExitStatus.usage)
        #expect(world.stderr == "aviary: --list takes no run id\n")
        #expect(world.daemon.changes.withLock { $0.asked }.isEmpty)
    }

    @Test func reviewListWithNothingSaysSo() async throws {
        let world = try RunWorld()
        #expect(try await world.list(["review"]) == 0)
        #expect(world.stdout == "No finished runs with changes.\n")
    }
}
