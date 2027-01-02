import AviaryKit
import AviaryRemoteTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRemote

private typealias Body = [String: Any]

private actor Kept: ClusterRunStore {
    var runs: [String: ClusterRun] = [:]
    var records: [String: [Data]] = [:]
    func all() -> [ClusterRun] { Array(runs.values) }
    func save(_ run: ClusterRun) { runs[run.id] = run }
    func remove(_ id: String) { runs[id] = nil }
    func append(run: String, number: Int, record: Data) throws(AviaryError) {
        guard number == records[run, default: []].count + 1 else {
            throw AviaryError(.internal, message: "a hole")
        }
        records[run, default: []].append(record)
    }
    func last(run: String) -> (number: Int, head: String?) {
        let count = records[run]?.count ?? 0
        return (count, count == 0 ? nil : "sha384:head\(count)")
    }
}

private final class Parts: ClusterLineParts {
    let answer = Mutex<AccessAnswer?>(.once)
    let signed = Mutex(0)
    let withdrawn = Mutex(0)
    let waits: Bool
    init(waits: Bool = false) { self.waits = waits }
    func known(host: String, key: Data) async -> String? { "same" }
    func ask(run: ClusterRun, _ question: ClusterSignQuestion) async -> AccessAnswer? {
        if waits {
            try? await Task.sleep(for: .seconds(60))
            withdrawn.withLock { $0 += 1 }
        }
        return answer.withLock { $0 }
    }
    func agent(_ message: Data, key: Data) async -> Data? {
        signed.withLock { $0 += 1 }
        return key
    }
    func signIn(agent: String, slot: String, choice: String) async -> ClusterSignIn? {
        agent == "agent" && slot == "s" && choice == "c"
            ? ClusterSignIn(token: "t", account: "a") : nil
    }
}

private struct Bench {
    let place = FakePlace()
    let keys = MemoryPlaceKeys()
    let store = Kept()
    let parts: Parts
    let runs: ClusterRuns
    let placeId: String

    init(parts: Parts = Parts()) async throws {
        self.parts = parts
        let places = ClusterPlaces(folder: place.root.appendingPathComponent("list"), keys: keys)
        placeId = try await places.add(path: try writePlaceFile(in: place.root), name: "The team")
            .id
        runs = ClusterRuns(
            places: places, store: store, keys: keys, launch: place.launch, parts: parts,
            resources: "/app", pause: .milliseconds(5))
    }

    func want() -> ClusterStart {
        var want = ClusterStart(placeId: placeId, agentId: "agent", projectRoot: "/p", cwd: "/p")
        want.level = "container"
        return want
    }

    func until(_ what: String, _ good: () async -> Bool) async throws {
        for _ in 0..<2000 {
            if await good() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("never: \(what)")
    }
}

@Suite struct ClusterPlacesTests {
    @Test func aPlaceIsAddedKeptAndRemoved() async throws {
        let fake = FakePlace()
        let keys = MemoryPlaceKeys()
        let folder = fake.root.appendingPathComponent("list")
        let places = ClusterPlaces(folder: folder, keys: keys)
        let place = try await places.add(
            path: try writePlaceFile(in: fake.root), name: " The team ")
        #expect(place.name == "The team" && place.identity == "IDENTITY" && place.createdBy == nil)
        #expect(place.relayPort == 6443)
        #expect(keys.read(place.id) == Data("KEY".utf8))
        let file = folder.appendingPathComponent("places.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("KEY"))
        let rights = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
        #expect(rights as? Int == 0o600)
        #expect(try await ClusterPlaces(folder: folder, keys: keys).all() == [place])
        await #expect(throws: AviaryError.self) {
            try await places.add(path: try writePlaceFile(in: fake.root), name: "The team")
        }
        try await places.remove(place.id)
        #expect(try await places.all().isEmpty)
        #expect(keys.read(place.id) == nil)
    }

    @Test(arguments: [
        "another member", "http", "no identity", "two addresses", "no key", "a control character",
    ]) func aFileThatIsNoPlaceIsRefused(_ fault: String) async throws {
        let fake = FakePlace()
        let path = try writePlaceFile(in: fake.root) { file in
            switch fault {
            case "another member": file["command"] = "x"
            case "http": file["relay"] = "http://example.com"
            case "no identity": file["identity_file"] = nil
            case "two addresses": file["server"] = "https://example.com"
            case "no key": file["key_file"] = nil
            default: break
            }
        }
        let places = ClusterPlaces(
            folder: fake.root.appendingPathComponent("list"), keys: MemoryPlaceKeys())
        await #expect(throws: AviaryError.self) {
            try await places.add(
                path: path, name: fault == "a control character" ? "a\u{1b}[2J" : "a")
        }
        #expect(try await places.all().isEmpty)
    }
}

@Suite struct ClusterRunsTests {
    @Test func aRunIsStartedFollowedAndKept() async throws {
        let bench = try await Bench()
        bench.place.state.withLock { $0.records = [#"{"seq":1}"#, #"{"seq":2}"#] }
        var want = bench.want()
        want.prompt = "do it"
        want.settings = Data(#"{"run.network.allow":["example.com"],"n":5}"#.utf8)
        want.signIn = .init(
            slot: "s", choice: "key", title: "A key", value: Data("value".utf8),
            gateway: "models.example")
        want.copy = "/copy"
        let made = Held<[String]>([])
        want.created = { run in made.change { $0.append(run) } }
        let words = Held<[String]>([])
        let run = try await bench.runs.start(want) { word in words.change { $0.append(word) } }
        #expect(made.value == [run.id])
        #expect(words.value.contains { $0.contains("it leads out") && !$0.contains("\n") })
        #expect(bench.place.bodies("pack").count == 1)
        #expect(run.level == "container" && run.runState == .queued && run.signIn == "A key")

        let request = try #require(bench.place.bodies("create").first?["request"] as? Body)
        #expect((request["settings"] as? Body)?["n"] as? Int == 5)
        #expect((request["inputs"] as? Body)?.count == 2 && request["line"] == nil)
        #expect(!String(describing: request).contains("value"))
        let inputs = bench.place.bodies("input").compactMap { $0["name"] as? String }
        #expect(inputs == ["prompt", "files"])
        // The key is asked for and sealed with the host that it may go to.
        let asked = (request["secrets"] as? [Body])?.first?["use"] as? Body
        let sealed = bench.place.bodies("secrets")
        let given = (sealed.first?["secrets"] as? [Body])?.first?["use"] as? Body
        #expect(asked?["hosts"] as? [String] == ["models.example"])
        #expect(sealed.count == 1 && given?["hosts"] as? [String] == ["models.example"])

        try await bench.until("two records") { await bench.store.records[run.id]?.count == 2 }
        bench.place.event(3, "seal", "{}", more: #","verified":2"#)
        try await bench.until("the seal") { await bench.runs.run(run.id)?.verified == 2 }
        bench.place.ended()
        try await bench.until("the end") { await bench.runs.run(run.id)?.logComplete == true }
        let end = try #require(await bench.store.runs[run.id])
        #expect(end.runState == .completed && end.exitStatus == 3 && end.endReason == "exited")
        #expect(end.changesTaken == false)
        #expect(try await bench.runs.takeChanges(run.id, into: "/copy"))
        #expect(bench.place.bodies("take-changes").first?["dir"] as? String == "/copy")
        try await bench.runs.changesAreTaken(run.id)
        #expect(await bench.store.runs[run.id]?.changesTaken == true)
        // Only the helpers for the copy have a folder of this Mac.
        #expect(
            bench.place.state.withLock { $0.folders.compactMap(\.?.project) } == ["/copy", "/copy"])
        #expect(end.endedAt != nil && (end.endedAt ?? 0) - (end.startedAt ?? 0) == 60_000_000)
        await bench.runs.close()
    }

    @Test func aRunIsFollowedAgainAfterABreakAndANewStart() async throws {
        let bench = try await Bench()
        bench.place.state.withLock { $0.records = [#"{"seq":1}"#] }
        let run = try await bench.runs.start(bench.want())
        try await bench.until("a record") { await bench.store.records[run.id]?.count == 1 }
        bench.place.state.withLock { $0.records.append(#"{"seq":2}"#) }
        bench.place.tell(
            "follow", "error", #"{"code":"no_connection","message":"EOF","passing":true}"#)
        try await bench.until("the next record") { await bench.store.records[run.id]?.count == 2 }
        #expect(bench.place.bodies("follow").last?["head"] as? String == "sha384:head1")
        await bench.runs.close()

        bench.place.state.withLock { $0.records.append(#"{"seq":3}"#) }
        let again = ClusterRuns(
            places: bench.runs.places, store: bench.store, keys: bench.keys,
            launch: bench.place.launch, parts: bench.parts, resources: "/app",
            pause: .milliseconds(5))
        try await again.resume()
        try await bench.until("the third record") { await bench.store.records[run.id]?.count == 3 }
        await #expect(throws: AviaryError.self) { try await again.forget(run.id) }
        await #expect(throws: AviaryError.self) { try await again.removePlace(bench.placeId) }
        bench.place.ended()
        try await bench.until("the end") { await again.run(run.id)?.logComplete == true }
        try await again.forget(run.id)
        try await again.removePlace(bench.placeId)
        #expect(await bench.store.runs.isEmpty)
        await again.close()
    }

    @Test func aRefusalIsShownAsTextAndEndsTheRun() async throws {
        let bench = try await Bench()
        bench.place.state.withLock { $0.refusal = "create" }
        var want = bench.want()
        do {
            _ = try await bench.runs.start(want)
            Issue.record("it was not refused")
        } catch {
            #expect(error.message == "The place says: No [2J here.")
        }
        bench.place.state.withLock { $0.refusal = "secrets" }
        want.signIn = .init(slot: "s", choice: "key", title: "A key", value: Data("v".utf8))
        await #expect(throws: AviaryError.self) { try await bench.runs.start(want) }
        #expect(bench.place.bodies("stop").count == 1)
        await bench.runs.close()
    }

    @Test func aLogThatIsNotGoodIsNotFollowedAgain() async throws {
        let bench = try await Bench()
        let run = try await bench.runs.start(bench.want())
        try await bench.until("follow") { !bench.place.bodies("follow").isEmpty }
        bench.place.tell(
            "follow", "error", #"{"code":"log_not_good","message":"record 2","passing":false}"#)
        try await bench.until("the fault") { await bench.runs.run(run.id)?.logFault == "record 2" }
        #expect(bench.place.bodies("follow").count == 1)
        await bench.runs.close()
    }

    @Test func theLineAsksThisMac() async throws {
        let bench = try await Bench()
        var want = bench.want()
        want.signWith = "ssh-ed25519 AAAA"
        want.signIn = .init(slot: "s", choice: "c", title: "ChatGPT of this Mac", value: nil)
        want.live = LiveFolder(dir: "/p", state: "/s")
        let run = try await bench.runs.start(want)
        #expect(run.channels == ["sign", "model", "files"] && run.needsMac)
        #expect(bench.keys.read("line_\(run.id)") != nil)
        #expect(bench.place.bodies("secrets").isEmpty)
        try await bench.until("the line") { bench.place.state.withLock { $0.open["line"] } != nil }
        #expect(bench.place.bodies("line").first?["resources"] as? String == "/app")
        #expect(bench.place.state.withLock { $0.folders.last } == .init(project: "/p", state: "/s"))

        bench.place.tell("line", "line", #"{"up":true}"#)
        bench.place.tell(
            "line", "folder",
            #"{"files":4,"took":1,"gave":2,"conflicts":["a"],"waiting":1,"stays":0}"#)
        try await bench.until("the folder") { await bench.runs.now(run.id).folder?.files == 4 }
        #expect(await bench.runs.now(run.id).line == true)

        let sign =
            #"{"question":%,"key":"SHA256:a","git":true,"host_checked":false,"host_elsewhere":false,"once_only":false}"#
        bench.place.tell("line", "ask-agent", #"{"question":1,"message":"DQ=="}"#)
        try await bench.until("the refusal") { bench.place.bodies("reply").count == 1 }
        #expect(
            bench.place.bodies("reply")[0]["failed"] as? Bool == true, "nobody allowed a signature")
        bench.place.tell("line", "ask-sign", sign.replacingOccurrences(of: "%", with: "2"))
        try await bench.until("the answer") { bench.place.bodies("reply").count == 2 }
        #expect(bench.place.bodies("reply")[1]["answer"] as? String == "once")
        bench.place.tell("line", "ask-agent", #"{"question":3,"message":"DQ=="}"#)
        try await bench.until("the signature") { bench.place.bodies("reply").count == 3 }
        #expect(bench.place.bodies("reply")[2]["data"] as? String == "AQI=")
        bench.place.tell("line", "ask-agent", #"{"question":4,"message":"DQ=="}"#)
        try await bench.until("the second refusal") { bench.place.bodies("reply").count == 4 }
        #expect(bench.parts.signed.withLock { $0 } == 1, "once is for one signature")
        bench.place.tell("line", "ask-sign-in", #"{"question":5}"#)
        try await bench.until("the sign-in") { bench.place.bodies("reply").count == 5 }
        #expect(bench.place.bodies("reply")[4]["token"] as? String == "t")
        await bench.runs.close()
        #expect(await bench.runs.now(run.id).line == false)
    }

    @Test func aQuestionThatIsOverIsTakenAway() async throws {
        let bench = try await Bench(parts: Parts(waits: true))
        var want = bench.want()
        want.signWith = "ssh-ed25519 AAAA"
        _ = try await bench.runs.start(want)
        try await bench.until("the line") { bench.place.state.withLock { $0.open["line"] } != nil }
        bench.place.tell(
            "line", "ask-sign",
            #"{"question":1,"key":"SHA256:a","git":true,"host_checked":false,"host_elsewhere":false,"once_only":false}"#
        )
        try await Task.sleep(for: .milliseconds(50))
        bench.place.tell("line", "question-over", #"{"question":1}"#)
        try await bench.until("no dialog") { bench.parts.withdrawn.withLock { $0 } == 1 }
        #expect(bench.place.bodies("reply").isEmpty)
        await bench.runs.close()
    }

    @Test func aTerminalSpeaksTheFramesOfALocalRun() async throws {
        let bench = try await Bench()
        bench.place.state.withLock {
            $0.run = #"{"id":"\#(FakePlace.run)","state":"running","level":"container"}"#
        }
        let run = try await bench.runs.start(bench.want())
        let handle = try await bench.runs.attach(run.id)
        try await bench.until("attach") { bench.place.state.withLock { $0.open["attach"] } != nil }
        let typed = try TerminalFrame.data([UInt8]("ls\r".utf8)).frame(direction: .toGuest)
            .encoded()
        let size = try TerminalFrame.resize(rows: 24, columns: 80).frame(direction: .toGuest)
            .encoded()
        try handle.write(contentsOf: Data(typed + size))
        try await bench.until("typed") { bench.place.bodies("resize").count == 1 }
        #expect(
            bench.place.bodies("type").first?["data"] as? String
                == Data("ls\r".utf8).base64EncodedString())
        bench.place.tell("attach", "attached", #"{"exec_id":"main","terminal_filter":true}"#)
        try await bench.until("the size again") { bench.place.bodies("resize").count == 2 }
        bench.place.tell("attach", "output", #"{"stream":1,"position":5,"data":"aGVsbG8="}"#)
        bench.place.tell("attach", "answer", #"{"exit":{"reason":"exited","exit_status":7}}"#)
        let all = try await Task.detached { try handle.readToEnd() ?? Data() }.value
        let want =
            try TerminalFrame.data([UInt8]("hello".utf8)).frame(direction: .fromGuest).encoded()
            + TerminalFrame.exit(code: 7, signal: 0).frame(direction: .fromGuest).encoded()
        #expect([UInt8](all) == want)
        try await bench.until("taken") {
            bench.place.bodies("taken").contains { $0["position"] as? Int == 10 }
        }
        await bench.runs.close()
    }

    @Test func aPlaceThatDoesNotCleanItsOutputIsNotShown() async throws {
        let bench = try await Bench()
        bench.place.state.withLock {
            $0.run = #"{"id":"\#(FakePlace.run)","state":"running","level":"container"}"#
        }
        let run = try await bench.runs.start(bench.want())
        let handle = try await bench.runs.attach(run.id)
        try await bench.until("attach") { bench.place.state.withLock { $0.open["attach"] } != nil }
        bench.place.tell("attach", "attached", #"{"exec_id":"main","terminal_filter":false}"#)
        bench.place.tell("attach", "output", #"{"stream":1,"position":0,"data":"aGVsbG8="}"#)
        #expect(try await Task.detached { try handle.readToEnd() ?? Data() }.value.isEmpty)
        #expect(await bench.runs.now(run.id).terminal?.contains("does not clean") == true)
        await bench.runs.close()
    }
}

private final class Held<T: Sendable>: Sendable {
    private let state: Mutex<T>
    init(_ value: T) { state = Mutex(value) }
    var value: T { state.withLock { $0 } }
    func change(_ body: @Sendable (inout T) -> Void) { state.withLock { body(&$0) } }
}
