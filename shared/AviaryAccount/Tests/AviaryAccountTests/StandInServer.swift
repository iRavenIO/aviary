import Darwin
import Foundation

/// A stand-in for the server, on 127.0.0.1 alone. Its switches can be moved at any time.
final class StandInServer: @unchecked Sendable {
    struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var body: [String: Any]
    }
    struct Reply {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
    }
    struct Provider {
        var id: String
        var name: String
        var kind: String
    }
    /// The server names the policy, does not name it, or has no documents (older than Odin 0.6.0).
    enum Documents { case named, unnamed, absent }
    struct Settings {
        var password = true
        var emailCode = true
        var passkey = true
        var providers: [Provider] = []
        var secondFactor = false
        /// The state of a sign-in in place of the usual one.
        var state: String?
        var verification = true
        var policy: Data?
        var policyVersion = 0
        var documents = Documents.named
        /// The right to read the settings of the server. An ordinary person does not have it.
        var mayReadSettings = false
        var registration = "open"
        /// Answers every request with this status, `rate_limited` for 429.
        var failWith: Int?
        /// Closes the connection without an answer.
        var drop = false
        var mailDown = false
        var redirectTo: String?
        /// Pads every good answer beyond any limit.
        var oversize = false
        var loginAge: TimeInterval = 0
        /// A revocation gets no answer while this holds.
        var holdRevocation = false
    }
    private struct Transaction {
        var secret: String
        var state = "first_factor"
        var email = ""
    }

    static let clientID = "cli_standin"
    static let password = "correct-horse-battery"
    static let totp = "123456"

    private let lock = NSLock()
    private var settings = Settings()
    private var transactions: [String: Transaction] = [:]
    private var accounts: [String: (password: String, proven: Bool)] = [:]
    private var codes: [String: String] = [:]
    private(set) var issued: [String] = []
    private var live: Set<String> = []
    private var log: [String] = []
    private var socket: Int32 = -1
    private var stopped = false
    private(set) var port: UInt16 = 0

    var address: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var requests: [String] { locked { log } }
    var tokens: [String] { locked { issued } }

    func set(_ change: (inout Settings) -> Void) { locked { change(&settings) } }
    /// Ends every session at the server.
    func endSessions() { locked { live = [] } }
    func addAccount(_ email: String, proven: Bool = true) {
        locked { accounts[email] = (Self.password, proven) }
    }
    func openProofLink(_ email: String) {
        locked {
            accounts[email]?.proven = true
            for (id, t) in transactions where t.email == email && t.state == "verify_email" {
                transactions[id]?.state = "ready"
            }
        }
    }
    func hasAccount(_ email: String) -> Bool { locked { accounts[email] != nil } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    init() throws {
        socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = Self.local(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, length) == 0 && listen(socket, 64) == 0
                    && getsockname(socket, $0, &length) == 0
            }
        }
        guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        let listening = socket
        Thread.detachNewThread {
            // The loop closes its own socket. Closed from outside, its number could go to another server while
            // this loop still accepts on it.
            defer { close(listening) }
            while true {
                let client = accept(listening, nil, nil)
                if client < 0 || self.locked({ self.stopped }) {
                    if client >= 0 { close(client) }
                    return
                }
                var on: Int32 = 1
                setsockopt(
                    client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread {
                    self.serve(client)
                    close(client)
                }
            }
        }
    }

    /// Wakes the loop with a last connection, which ends it.
    func stop() {
        locked { stopped = true }
        let wake = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = Self.local(port: port)
        _ = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(wake, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        close(wake)
    }

    private static func local(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    private func serve(_ client: Int32) {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        var request: Request?
        while request == nil {
            let count = recv(client, &chunk, chunk.count, 0)
            if count <= 0 { return }
            data.append(contentsOf: chunk[0..<count])
            request = Self.parse(data)
        }
        guard let request else { return }
        if request.path == "/heimdall/revoke" {
            locked { log.append("held revocation") }
            while locked({ settings.holdRevocation && !stopped }) { usleep(2000) }
        }
        guard let reply = locked({ answer(request) }) else { return }
        var head =
            "HTTP/1.1 \(reply.status) X\r\nConnection: close\r\nContent-Length: \(reply.body.count)\r\n"
        for (name, value) in reply.headers { head += "\(name): \(value)\r\n" }
        var out = Data((head + "\r\n").utf8)
        out.append(reply.body)
        out.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = send(client, bytes.baseAddress! + sent, bytes.count - sent, 0)
                if count <= 0 { return }
                sent += count
            }
        }
    }

    private static func parse(_ data: Data) -> Request? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(
            separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }
        let body = data[end.upperBound...]
        if body.count < Int(headers["content-length"] ?? "0") ?? 0 { return nil }
        var fields: [String: Any] = [:]
        if headers["content-type"]?.hasPrefix("application/x-www-form-urlencoded") == true {
            var parts = URLComponents()
            parts.percentEncodedQuery = String(decoding: body, as: UTF8.self)
            for item in parts.queryItems ?? [] { fields[item.name] = item.value }
        } else if !body.isEmpty {
            fields = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] ?? [:]
        }
        return Request(
            method: String(first[0]), path: String(first[1]), headers: headers, body: fields)
    }

    private func json(_ value: Any, _ status: Int = 200) -> Reply {
        Reply(
            status: status, headers: ["Content-Type": "application/json"],
            body: try! JSONSerialization.data(withJSONObject: value))
    }

    /// The message repeats the request, as a careless server might.
    private func fail(
        _ status: Int, _ code: String, _ request: Request, _ details: [String: Any] = [:]
    ) -> Reply {
        var reply = json(
            [
                "error": [
                    "code": code, "message": "\(request.body) \(request.headers)",
                    "details": details,
                ]
            ], status)
        if status == 429 { reply.headers["Retry-After"] = "60" }
        return reply
    }

    private func transaction(_ id: String, secret: Bool = false) -> Reply {
        let t = transactions[id]!
        var value: [String: Any] = [
            "transaction": id, "mode": "direct", "state": t.state, "scopes": [String](),
            "registration": settings.registration,
            "client": ["id": Self.clientID, "name": "Aviary"],
            "ways": [
                "password": settings.password, "email_code": settings.emailCode,
                "passkey": settings.passkey,
                "providers": settings.providers.map {
                    ["id": $0.id, "name": $0.name, "kind": $0.kind]
                },
            ],
        ]
        if secret { value["transaction_secret"] = t.secret }
        return json(value)
    }

    static func jwt(_ claims: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: claims)
        let text = data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJub25lIn0.\(text).c2ln"
    }

    private func tokens(nonce: String? = nil) -> Reply {
        let access = Self.jwt(["sub": "usr_1", "aud": ["odin", Self.clientID], "n": issued.count])
        let refresh = "refresh-\(UUID().uuidString)"
        issued += [access, refresh]
        live = [access, refresh]
        var value: [String: Any] = [
            "access_token": access, "refresh_token": refresh, "expires_in": 3600,
            "token_type": "Bearer",
        ]
        if let nonce {
            value["id_token"] = Self.jwt([
                "iss": "http://127.0.0.1:\(port)/heimdall", "aud": Self.clientID, "sub": "usr_1",
                "nonce": nonce,
                "name": "Pat", "exp": Date().timeIntervalSince1970 + 600,
            ])
        }
        return json(value)
    }

    /// The nonce of a sign-in through the web, as the authorize address gave it.
    func allowCode(_ code: String, nonce: String) { locked { codes[code] = nonce } }

    private func answer(_ request: Request) -> Reply? {
        log.append("\(request.method) \(request.path)")
        guard var reply = route(request) else { return nil }
        // A good answer, only too large.
        if settings.oversize { reply.body = Data(repeating: 0x20, count: 2 << 20) + reply.body }
        return reply
    }

    private func route(_ request: Request) -> Reply? {
        if settings.drop { return nil }
        if let to = settings.redirectTo {
            return Reply(status: 307, headers: ["Location": to + request.path])
        }
        // As a proxy or another web server answers: no code.
        if settings.failWith == 404 { return Reply(status: 404, body: Data("Not Found".utf8)) }
        if let status = settings.failWith {
            return fail(status, status == 429 ? "rate_limited" : "internal_error", request)
        }
        let text = { (name: String) in request.body[name] as? String ?? "" }
        let id = text("transaction")
        if request.body["transaction"] != nil,
            transactions[id]?.secret != text("transaction_secret")
        {
            return fail(410, "transaction_expired", request)
        }
        let token = request.headers["authorization"].map { String($0.dropFirst("Bearer ".count)) }
        let signedIn = token.map { live.contains($0) } ?? false
        switch "\(request.method) \(request.path)" {
        case "POST /heimdall/v1/signin/start":
            guard text("client_id") == Self.clientID else {
                return fail(404, "not_found", request)
            }
            let new = "txn_\(transactions.count)"
            transactions[new] = Transaction(secret: "secret-\(UUID().uuidString)")
            issued.append(transactions[new]!.secret)
            return transaction(new, secret: true)
        case "POST /heimdall/v1/signin/transaction": return transaction(id)
        case "POST /heimdall/v1/signin/password":
            guard let account = accounts[text("email")], account.password == text("password") else {
                return fail(401, "invalid_credentials", request)
            }
            transactions[id]!.email = text("email")
            transactions[id]!.state =
                settings.state
                ?? (!account.proven
                    ? "verify_email" : settings.secondFactor ? "second_factor" : "ready")
            return transaction(id)
        case "POST /heimdall/v1/signin/totp":
            guard text("code") == Self.totp else {
                return fail(401, "invalid_credentials", request)
            }
            transactions[id]!.state = "ready"
            return transaction(id)
        case "POST /heimdall/v1/signin/finish":
            guard transactions[id]?.state == "ready" else {
                return fail(409, "version_conflict", request)
            }
            transactions[id] = nil
            return tokens()
        case "POST /heimdall/v1/register":
            if (text("password")).count < 10 {
                return fail(400, "invalid_request", request, ["field": "password"])
            }
            let proven = !settings.verification
            // The answer is the same when no account is made.
            if settings.registration == "open", accounts[text("email")] == nil {
                accounts[text("email")] = (text("password"), proven)
            }
            transactions[id]!.email = text("email")
            transactions[id]!.state = proven ? "ready" : "verify_email"
            return transaction(id)
        case "POST /heimdall/v1/register/resend":
            return settings.mailDown ? fail(503, "queue_unavailable", request) : Reply(status: 202)
        case "POST /heimdall/v1/password/forgot":
            return settings.mailDown ? fail(503, "queue_unavailable", request) : Reply(status: 204)
        case "POST /heimdall/token":
            if text("grant_type") == "authorization_code" {
                guard let nonce = codes.removeValue(forKey: text("code")) else {
                    return json(["error": "invalid_grant"], 400)
                }
                return tokens(nonce: nonce)
            }
            return live.contains(text("refresh_token"))
                ? tokens() : json(["error": "invalid_grant"], 400)
        case "POST /heimdall/revoke":
            live.remove(text("token"))
            return Reply(status: 200)
        case "GET /heimdall/userinfo":
            return signedIn
                ? json(["sub": "usr_1", "name": "Pat"]) : fail(401, "invalid_token", request)
        case "DELETE /heimdall/v1/me":
            guard signedIn else { return fail(401, "invalid_token", request) }
            if let given = request.body["password"] as? String {
                guard given == Self.password else {
                    return fail(401, "invalid_credentials", request)
                }
            } else if settings.loginAge >= 600 {
                return fail(403, "forbidden", request, ["reason": "sign_in_again"])
            }
            accounts = [:]
            live = []
            return Reply(status: 204)
        case "GET /odin/v1/settings/aviary.policy":
            // The right is looked at before the name.
            guard signedIn else { return fail(401, "invalid_token", request) }
            guard settings.mayReadSettings else { return fail(403, "forbidden", request) }
            return fail(404, "setting_unknown", request)
        case "GET /odin/v1/documents/aviary.policy":
            if settings.documents == .absent { return fail(404, "not_found", request) }
            guard signedIn else { return fail(401, "invalid_token", request) }
            if settings.documents == .unnamed { return fail(404, "document_unknown", request) }
            guard let policy = settings.policy else { return Reply(status: 204) }
            let tag = "\"\(settings.policyVersion)\""
            if request.headers["if-none-match"] == tag {
                return Reply(status: 304, headers: ["ETag": tag])
            }
            return Reply(
                status: 200, headers: ["ETag": tag, "Content-Type": "application/yaml"],
                body: policy)
        default: return fail(404, "not_found", request)
        }
    }
}
