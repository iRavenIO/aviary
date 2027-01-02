import AviaryKit
import AviaryRemote
import Darwin
import Foundation
import Synchronization

private typealias Body = [String: Any]

/// A helper with a place behind it, played by the test. It answers each request at once.
public final class FakePlace: Sendable {
    public struct State {
        public var asked: [(type: String, body: Data)] = []
        public var run =
            #"{"id":"run_01HZ0000000000000000000000","state":"waiting","level":"container"}"#
        public var records: [String] = []
        /// The open requests `follow`, `attach` and `line`: their socket and number.
        public var open: [String: (fd: Int32, id: Int)] = [:]
        public var refusal: String?
        public var folders: [RemoteLaunch.Folder?] = []
        public var replies: [Data] = []
        public var ends = 0
        /// The files that the run changed: what `take-changes` writes.
        public var changed: [String: String] = [:]
    }
    public static let run = "run_01HZ0000000000000000000000"
    public let state = Mutex(State())
    public let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "cluster-\(UUID().uuidString)")

    public init() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    public var launch: RemoteLaunch {
        RemoteLaunch { [self] _, folder, _ in
            var pair: [Int32] = [-1, -1]
            precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let fd = pair[1]
            var on: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let connection = RemoteConnection(socket: pair[0])
            let own = root.appendingPathComponent(UUID().uuidString)
            try? FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
            state.withLock { $0.folders.append(folder) }
            Self.say(fd, "hello", 0, #"{"protocol":1}"#)
            Thread { [self] in
                while let (type, id, body) = Self.hear(fd) { answer(fd, type, id, body, own) }
                Darwin.close(fd)
            }.start()
            return .init(connection: connection, folder: own.path) {
                connection.close()
                self.state.withLock { $0.ends += 1 }
            }
        }
    }

    static func say(_ fd: Int32, _ type: String, _ id: Int, _ body: String) {
        let message = Data(#"{"version":1,"type":"\#(type)","id":\#(id),"body":\#(body)}"#.utf8)
        var frame = withUnsafeBytes(of: UInt32(message.count).bigEndian) { Data($0) }
        frame.append(message)
        _ = frame.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    private static func exactly(_ fd: Int32, _ count: Int) -> Data? {
        var out = Data(count: count)
        let good = out.withUnsafeMutableBytes { bytes in
            var at = 0
            while at < count {
                let n = Darwin.read(fd, bytes.baseAddress! + at, count - at)
                if n <= 0 { return false }
                at += n
            }
            return true
        }
        return good ? out : nil
    }

    private static func hear(_ fd: Int32) -> (String, Int, Data)? {
        guard let head = exactly(fd, 4),
            let text = exactly(fd, head.reduce(0) { $0 << 8 | Int($1) }),
            let all = try? JSONSerialization.jsonObject(with: text) as? Body,
            let type = all["type"] as? String, let id = all["id"] as? Int, let body = all["body"],
            let data = try? JSONSerialization.data(withJSONObject: body)
        else { return nil }
        return (type, id, data)
    }

    private func answer(_ fd: Int32, _ type: String, _ id: Int, _ body: Data, _ own: URL) {
        let (run, records, refusal) = state.withLock { state in
            state.asked.append((type, body))
            return (state.run, state.records, state.refusal)
        }
        if refusal == type {
            return Self.say(
                fd, "error", id,
                #"{"code":"policy_refused","message":"No\u001b[2J here.","passing":false}"#)
        }
        switch type {
        case "taken", "resize", "type", "type-end": break
        case "cancel":
            Self.say(fd, "error", id, #"{"code":"cancelled","message":"x","passing":false}"#)
        case "reply": state.withLock { $0.replies.append(body) }
        case "new-line":
            Self.say(
                fd, "answer", id,
                #"{"line":{"pin":"sha384:00","channels":["sign","model","files"]},"kept":{"sign_with":"AQI=","model":{"agent":"agent","slot":"s","choice":"c"},"own":"AA=="}}"#
            )
        case "pack", "fetch":
            let file =
                ((try? JSONSerialization.jsonObject(with: body)) as? Body)?["file"] as? String ?? ""
            try? Data("archive".utf8).write(to: own.appendingPathComponent(file))
            Self.say(
                fd, "answer", id,
                #"{"bytes":7,"digest":"sha384:22","left":{"out\n":"it leads out"}}"#)
        case "take-changes":
            let asked = (try? JSONSerialization.jsonObject(with: body)) as? Body
            let file = asked?["file"] as? String ?? ""
            for (name, text) in state.withLock({ $0.changed }) {
                try? Data(text.utf8).write(
                    to: URL(fileURLWithPath: asked?["dir"] as? String ?? "").appendingPathComponent(
                        name))
            }
            let there = FileManager.default.fileExists(
                atPath: own.appendingPathComponent(file).path)
            Self.say(
                fd, there ? "answer" : "error", id,
                there ? "{}" : #"{"code":"failed","message":"x","passing":false}"#)
        case "result":
            Self.say(
                fd, "answer", id, #"{"parts":[{"part":"changes","bytes":7,"digest":"sha384:22"}]}"#)
        case "create":
            Self.say(fd, "answer", id, #"{"run":\#(run),"request_digest":"sha384:11"}"#)
        case "get", "stop": Self.say(fd, "answer", id, run)
        case "access-requests":
            Self.say(fd, "answer", id, #"{"access_requests":[{"id":"q1","kind":"host"}]}"#)
        case "follow":
            state.withLock { $0.open["follow"] = (fd, id) }
            let after =
                ((try? JSONSerialization.jsonObject(with: body)) as? Body)?["after"] as? Int ?? 0
            for (at, record) in records.enumerated() where at >= after {
                event(at - after + 1, "record", record, more: #","record":\#(at + 1)"#)
            }
        case "attach", "line": state.withLock { $0.open[type] = (fd, id) }
        default: Self.say(fd, "answer", id, "{}")
        }
    }

    public func event(_ number: Int, _ kind: String, _ data: String, more: String = "") {
        tell(
            "follow", "event",
            #"{"number":\#(number),"kind":"\#(kind)","data":"\#(Data(data.utf8).base64EncodedString())"\#(more)}"#
        )
    }

    /// Says something about an open request.
    public func tell(_ request: String, _ type: String, _ body: String) {
        guard let open = state.withLock({ $0.open[request] }) else { return }
        Self.say(open.fd, type, open.id, body)
    }

    public func bodies(_ type: String) -> [[String: Any]] {
        state.withLock { $0.asked.filter { $0.type == type }.map(\.body) }.compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? Body
        }
    }

    public func ended(_ state: String = "completed") {
        self.state.withLock {
            $0.run =
                #"{"id":"\#(Self.run)","state":"\#(state)","level":"container","started_at":"2027-01-02T10:00:00.000Z","ended_at":"2027-01-02T10:01:00.000Z","end":{"reason":"exited","exit_status":3}}"#
        }
        event(99, "state", "{}")
        tell("follow", "answer", #"{"record":2,"verified":2}"#)
    }
}

public final class MemoryPlaceKeys: PlaceKeyStore {
    public let all = Mutex<[String: Data]>([:])
    public init() {}
    public func read(_ account: String) -> Data? { all.withLock { $0[account] } }
    public func write(_ account: String, _ value: Data) { all.withLock { $0[account] = value } }
    public func delete(_ account: String) { all.withLock { $0[account] = nil } }
}

@discardableResult
public func writePlaceFile(in folder: URL, _ change: (inout [String: String]) -> Void = { _ in })
    throws -> String
{
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("IDENTITY".utf8).write(to: folder.appendingPathComponent("identity"))
    try Data("KEY".utf8).write(to: folder.appendingPathComponent("key"))
    var file = [
        "relay": "https://127.0.0.1:6443/relay", "fingerprint": "sha384:00",
        "identity_file": "identity", "key_file": "key", "created_by": "",
    ]
    change(&file)
    let path = folder.appendingPathComponent("place.json")
    try JSONEncoder().encode(file).write(to: path)
    return path.path
}
