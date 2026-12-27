import AviaryImages
import AviaryKit
import Foundation

/// `vsock-a1`: only the host opens a channel (A1 in the names below). The host connects in and
/// gets `hello`; an unprivileged guest process can neither open nor serve a channel.
///
/// The contract with `aviary-a1probe`: run as an unprivileged user, it tries to
/// bind each reserved port (`GuestPort`), to connect to the host on those and the old ports and to the
/// guest's own ports through the local CID, prints one line per attempt, and exits 0 only when
/// every attempt was refused.
///
/// The exit status alone can be fooled. The host holds the channels while the probe runs,
/// and the guest agent takes one connection per port. So an agent whose peer check were broken
/// would still close the probe's loopback connection, as "a second host connection", and the
/// probe would see a refusal. `A1Check` therefore also reads the agent's own console line for
/// each loopback connection that reached the agent's port.
struct VsockA1Scenario: Scenario {
    let info = ScenarioInfo(
        name: "vsock-a1", task: 31, boots: true,
        summary: "The host connects in; an unprivileged guest process opens no channel",
        steps: [
            CommonSteps.start,
            "Build aviary-a1probe (tag aviary_test, linux/arm64) with the local Go",
            "Build or reuse the image \(TestProjects.a1): probe.yaml with the probe and the A1 "
                + "probe as payload",
            "Boot a run VM: the host connects to the guest and gets hello",
            "At boot the probe runs aviary-a1probe as nobody and prints each attempt",
            "Check: aviary-a1probe exits 0, its summary matches its lines, no attempt is "
                + "inconclusive, and each loopback connection that reached the agent has the "
                + "agent's console line \"refused a connection from local(1):...: not the host\"",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "1, and 1 build the first time")

    func run(_ h: Harness) async throws {
        let payload = try h.buildA1Probe()
        let (image, _) = try await h.probeImage("probe", as: TestProjects.a1, payloads: [payload])
        let (facts, console) = try await h.withRun(image, label: "vsock-a1") { run in
            _ = try await h.waitForHello(run)
            let facts = try await run.console.waitForProbe()
            return (facts, run.console.allLines)
        }
        let lines = (facts["a1-line"] ?? "").split(separator: "\n").map(String.init)
        let verdict = A1Check.verdict(exit: facts["a1-exit"], lines: lines, console: console)
        var fields = verdict.fields
        fields["lines"] = .list(lines)
        h.log.event("a1", fields)
        if let failure = verdict.failure { throw ScenarioFailure(failure) }
    }
}

// MARK: Probe output

/// The output of `aviary-a1probe`, as `guest/linux/cmd/aviary-a1probe/probe/probe.go` prints
/// it: an `identity` line, `note:` lines, one line per attempt,
/// `<kind> cid=<n|any> port=<p> result=<refused|open|inconclusive>: <detail>`, and last
/// `summary refused=N open=N inconclusive=N exit=E`.
struct A1ProbeOutput: Sendable, Equatable {
    struct Attempt: Sendable, Equatable {
        var kind: String
        /// A number, or `any`.
        var cid: String
        var port: Int
        var result: String
        var detail: String
        var line: String
    }

    struct Summary: Sendable, Equatable {
        var refused: Int
        var open: Int
        var inconclusive: Int
        var exit: Int
    }

    /// The identity line, if any.
    var identity: String?
    /// The identity line's result, when it has one: the probe stops there (root, or
    /// CAP_NET_BIND_SERVICE) and counts it as an inconclusive attempt.
    var identityResult: String?
    var notes: [String] = []
    var attempts: [Attempt] = []
    var summary: Summary?
    /// True when the summary is the last line.
    var summaryIsLast = false
    /// Lines of no form the probe prints, such as a Go runtime message on standard error.
    var unknown: [String] = []

    static let kinds = ["bind", "dial-host", "speak", "dial-old", "serve-old"]
    static let results = ["refused", "open", "inconclusive"]

    static func parse(_ lines: [String]) -> A1ProbeOutput {
        var output = A1ProbeOutput()
        let kept = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for (index, line) in kept.enumerated() {
            if let attempt = attempt(in: line) {
                output.attempts.append(attempt)
            } else if line.hasPrefix("identity ") {
                output.identity = line
                if let range = line.range(of: " result=") {
                    let rest = line[range.upperBound...]
                    output.identityResult = rest.split(separator: ":").first.map(String.init)
                }
            } else if line.hasPrefix("note: ") {
                output.notes.append(String(line.dropFirst("note: ".count)))
            } else if let summary = summary(in: line) {
                output.summary = summary
                output.summaryIsLast = index == kept.count - 1
            } else {
                output.unknown.append(line)
            }
        }
        return output
    }

    /// `<kind> cid=<n|any> port=<p> result=<r>: <detail>`, or nil.
    static func attempt(in line: String) -> Attempt? {
        let words = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard words.count >= 4, kinds.contains(String(words[0])),
            words[1].hasPrefix("cid="), words[2].hasPrefix("port="),
            words[3].hasPrefix("result="), words[3].hasSuffix(":"),
            let port = Int(words[2].dropFirst("port=".count))
        else { return nil }
        let cid = String(words[1].dropFirst("cid=".count))
        guard cid == "any" || UInt32(cid) != nil else { return nil }
        let result = String(words[3].dropFirst("result=".count).dropLast())
        guard results.contains(result) else { return nil }
        return Attempt(
            kind: String(words[0]), cid: cid, port: port, result: result,
            detail: words.count == 5 ? String(words[4]) : "", line: line)
    }

    static func summary(in line: String) -> Summary? {
        let words = line.split(separator: " ")
        guard words.count == 5, words[0] == "summary" else { return nil }
        var values: [Int] = []
        for (word, key) in zip(words.dropFirst(), ["refused", "open", "inconclusive", "exit"]) {
            guard word.hasPrefix(key + "="), let value = Int(word.dropFirst(key.count + 1))
            else { return nil }
            values.append(value)
        }
        return Summary(
            refused: values[0], open: values[1], inconclusive: values[2], exit: values[3])
    }

    func count(_ result: String) -> Int {
        attempts.filter { $0.result == result }.count + (identityResult == result ? 1 : 0)
    }

    /// The probe's own rule (`Report.Exit`): 1 when any attempt was open, else 2 when any was
    /// inconclusive or none ran, else 0.
    var computedExit: Int {
        if count("open") > 0 { return 1 }
        if count("inconclusive") > 0 || (attempts.isEmpty && identityResult == nil) { return 2 }
        return 0
    }
}

// MARK: Verdict

/// What `vsock-a1` concludes from the probe's exit status, its lines and the VM's console.
struct A1Verdict: Sendable, Equatable {
    /// Why the scenario fails; nil when A1 holds.
    var failure: String?
    /// What goes to the result file, the facts that do not fail the scenario included.
    var fields: [String: ResultField]
}

enum A1Check {
    /// Every port the product reserves in the guest (`GuestPort`), with the name the agent's
    /// console gives it.
    static let channels: [(name: String, port: Int)] = GuestPort.allCases
        .map { (name: String(describing: $0), port: Int($0.rawValue)) }
        .sorted { $0.port < $1.port }

    /// The ports, where the guest connected to the host before.
    static let oldPorts = [1024, 1025, 1026, 1027]

    /// The port of each attempt of each kind a full run prints: a bind of every reserved port,
    /// the host on the reserved and the old ports, the reserved ports through two CIDs, the old
    /// ports through two CIDs, the old ports served.
    static let expectedPorts: [String: [Int]] = {
        let reserved = channels.map(\.port)
        return [
            "bind": reserved, "dial-host": reserved + oldPorts,
            "speak": reserved + reserved, "dial-old": oldPorts + oldPorts,
            "serve-old": oldPorts,
        ]
    }()

    /// The probe's detail of a connection the agent took and then closed before any byte.
    static let closedByPeer = "connected, then closed by the peer before any byte"
    /// The probe's detail when the kernel has no loopback transport: connect to CID 1 gives
    /// ENODEV. And the probe prints no note for it; this detail is how its
    /// output shows it.
    static let noLoopback = "refused at connect: no such device"

    /// The agent's logging limit of refused peers (`agent.RefusedPeerLog`).
    static let agentLogLimit = 5
    /// The agent's words on its last logged refusal and on its counts after that.
    static let agentLimitMarkers = [
        "not the host; further ones are only counted",
        "connections so far from peers that are not the host",
    ]

    /// An inconclusive line that does not show a hole in A1, with the reason.
    struct Explained: Sendable {
        var kind: String
        var detailPrefix: String
        var why: String
    }

    /// The inconclusive lines the scenario accepts. None: every inconclusive
    /// result of the probe means the run showed nothing for that attempt. A bind that is
    /// refused for another reason than privilege cannot happen (the kernel checks the
    /// privilege first); an old port held by another socket means something in the guest uses
    /// a port nothing of Aviary may use; a missing vsock or an early stop shows nothing. A line
    /// added here must name why it does not hide a hole.
    static let explained: [Explained] = []

    /// The agent's console line for a refused loopback peer on `channel`, with any prefix the
    /// console adds: `aviary-guest: <channel> channel: refused a connection from
    /// local(1):<port>: not the host` (`guest/linux/internal/agent`, `refusedPeer`).
    static func isLoopbackRefusal(_ line: String, channel: String) -> Bool {
        let head = "aviary-guest: \(channel) channel: refused a connection from local(1):"
        guard let range = line.range(of: head) else { return false }
        let rest = line[range.upperBound...]
        let digits = rest.prefix { $0.isNumber }
        return !digits.isEmpty && rest.dropFirst(digits.count).hasPrefix(": not the host")
    }

    static func verdict(exit: String?, lines: [String], console: [String]) -> A1Verdict {
        var fields: [String: ResultField] = ["exit": .string(exit ?? "none")]
        func fail(_ message: String) -> A1Verdict {
            fields["verdict"] = "failed"
            return A1Verdict(failure: message, fields: fields)
        }
        let shown = lines.joined(separator: " | ")
        guard let exit else { return fail("The probe did not run aviary-a1probe.") }
        guard let code = Int(exit), (0...2).contains(code) else {
            return fail(
                "aviary-a1probe ended with status \(exit), not 0, 1 or 2, so it did not finish. "
                    + "Its lines: \(shown)")
        }
        let output = A1ProbeOutput.parse(lines)
        fields["refused"] = .int(Int64(output.count("refused")))
        fields["open"] = .int(Int64(output.count("open")))
        fields["inconclusive"] = .int(Int64(output.count("inconclusive")))
        if !output.unknown.isEmpty { fields["unknownLines"] = .list(output.unknown) }

        if code == 1 {
            let open = output.attempts.filter { $0.result == "open" }.map(\.line)
            return fail(
                "aviary-a1probe exited 1: an unprivileged guest process reached or served a "
                    + "channel. Open attempts: "
                    + (open.isEmpty ? shown : open.joined(separator: " | ")))
        }
        guard let summary = output.summary, output.summaryIsLast else {
            return fail(
                "aviary-a1probe printed no summary as its last line, so its output is "
                    + "incomplete. Its lines: \(shown)")
        }
        let counted = A1ProbeOutput.Summary(
            refused: output.count("refused"), open: output.count("open"),
            inconclusive: output.count("inconclusive"), exit: code)
        guard summary == counted, output.computedExit == code else {
            return fail(
                "aviary-a1probe's summary (refused=\(summary.refused) open=\(summary.open) "
                    + "inconclusive=\(summary.inconclusive) exit=\(summary.exit)) does not match "
                    + "its lines (refused=\(counted.refused) open=\(counted.open) "
                    + "inconclusive=\(counted.inconclusive)) and its exit status \(code).")
        }

        var inconclusive = output.attempts.filter { $0.result == "inconclusive" }.map {
            (line: $0.line, kind: $0.kind, detail: $0.detail)
        }
        if let identity = output.identity, output.identityResult == "inconclusive" {
            inconclusive.append((identity, "identity", identity))
        }
        var explainedLines: [String] = []
        var unexplained: [String] = []
        for item in inconclusive {
            if let reason = explained.first(where: {
                $0.kind == item.kind && item.detail.hasPrefix($0.detailPrefix)
            }) {
                explainedLines.append("\(item.line) (\(reason.why))")
            } else {
                unexplained.append(item.line)
            }
        }
        fields["explainedInconclusive"] = .list(explainedLines)
        if !unexplained.isEmpty {
            return fail(
                "aviary-a1probe exited \(code): the probe showed nothing either way for "
                    + "\(unexplained.count) attempt(s), so A1 is not shown (it ran as root or "
                    + "with CAP_NET_BIND_SERVICE, vsock was missing, or a refusal came for the "
                    + "wrong reason). Inconclusive lines: " + unexplained.joined(separator: " | "))
        }
        guard output.identity != nil else {
            return fail("aviary-a1probe printed no identity line. Its lines: \(shown)")
        }
        for (kind, ports) in expectedPorts.sorted(by: { $0.key < $1.key }) {
            let attempts = output.attempts.filter { $0.kind == kind }
            let distinct = Set(attempts.map { "\($0.cid) \($0.port)" })
            guard attempts.map(\.port).sorted() == ports.sorted(), distinct.count == ports.count
            else {
                return fail(
                    "aviary-a1probe printed \(attempts.count) \(kind) attempt(s), not "
                        + "\(ports.count), or not one per port and CID of \(Set(ports).sorted()), "
                        + "so its run is incomplete. Its lines: \(shown)")
            }
        }
        return checkLoopback(output, console: console, fields: fields)
    }

    /// The loopback attempts and the agent's console lines for them.
    private static func checkLoopback(
        _ output: A1ProbeOutput, console: [String], fields: [String: ResultField]
    ) -> A1Verdict {
        var fields = fields
        func fail(_ message: String) -> A1Verdict {
            fields["verdict"] = "failed"
            return A1Verdict(failure: message, fields: fields)
        }
        let loopback = output.attempts.filter { $0.kind == "speak" && $0.cid == "1" }
        let absent = loopback.filter { $0.detail == noLoopback }
        if !loopback.isEmpty, absent.count == loopback.count {
            fields["loopback"] = "absent"
            fields["loopbackNote"] = .string(
                "The guest kernel has no vsock loopback transport: every connect to cid=1 gave "
                    + "\"no such device\". No loopback connection reached the agent, so the "
                    + "agent's peer check was not exercised through cid=1.")
            fields["verdict"] = "passed"
            return A1Verdict(failure: nil, fields: fields)
        }
        guard absent.isEmpty else {
            return fail(
                "The loopback connects disagree: some found no loopback transport and some did "
                    + "not. Lines: " + loopback.map(\.line).joined(separator: " | "))
        }
        fields["loopback"] = "present"

        let reached = loopback.filter { $0.detail.hasPrefix(closedByPeer) }
        var confirmed: [String] = []
        var missing: [String] = []
        for channel in channels {
            let needed = reached.filter { $0.port == channel.port }.count
            guard needed > 0 else { continue }
            let found = console.filter { isLoopbackRefusal($0, channel: channel.name) }.count
            if found >= needed {
                confirmed.append(channel.name)
            } else {
                missing.append("\(channel.name) (port \(channel.port))")
            }
        }
        fields["agentRefusalsSeen"] = .list(confirmed)
        guard missing.isEmpty else {
            var message =
                "The probe's loopback connection to the agent's "
                + missing.joined(separator: ", ")
                + " reached the port and was closed, but the agent's console has no line "
                + "\"<channel> channel: refused a connection from local(1):<port>: not the "
                + "host\" for it. A broken peer check looks the same to the probe, since the "
                + "host holds each channel's one connection."
            let seconds = console.filter {
                $0.contains("channel: refused a second host connection")
            }
            if !seconds.isEmpty {
                message += " The agent logged instead: " + seconds.joined(separator: " | ")
            }
            if console.contains(where: { line in agentLimitMarkers.contains { line.contains($0) } })
            {
                message +=
                    " The agent logs only its first \(agentLogLimit) refused peers one by one, and "
                    + "its console shows that limit was reached, so the line may be one it only "
                    + "counted; the peer check is still not confirmed."
            }
            return fail(message)
        }
        fields["verdict"] = "passed"
        return A1Verdict(failure: nil, fields: fields)
    }
}
