import Darwin
import Foundation

// Spike SD-1 (docs/plans/desktop-ssh-plan.md, "SD-1"), temporary. One run with the bash agent in
// Open network mode and a forwarded port (`-p macPort:22`). A guest script installs and starts
// openssh-server with a fresh key of the scenario. The runner then checks ssh, sftp and a refused
// password login from the Mac. With AVIARY_SD1_HOLD_MINUTES the run stays up so the owner can
// connect Claude Desktop. Everything stays in the scenario's own base folder.

/// `sd1-desktop-ssh`: SSH from the Mac into a run's VM through the port forwarding.
struct DesktopSshSpikeScenario: HostScenario {
    let info = ScenarioInfo(
        name: "sd1-desktop-ssh", task: 0, boots: true,
        summary: "Spike SD-1: sshd in a run, reached from the Mac through run -p, "
            + "optionally held open for Claude Desktop (temporary)",
        steps: RunKit.steps + [
            "Pick a free Mac port and make a fresh ed25519 key in the scenario folder",
            "Start a run with -p port:22 and a bash agent in Open network mode; answer root session",
            "Install and start openssh-server in the guest; it prints SD1 lines",
            "From the Mac: ssh login, sftp put and get, refused password login",
            "Optional hold (AVIARY_SD1_HOLD_MINUTES), then print the Claude files seen in the guest",
            "Print the hosts the gateway recorded for the run",
            RunKit.end,
        ],
        downloads: "Ubuntu openssh-server package in the VM, through the gateway",
        vmBoots: "1 run after the setup")

    private static let open = """

        run:
          network:
            mode: open
        """

    private static let scriptLimit = Duration.seconds(20 * 60)

    /// The guest script. `key` is the Mac's public key line, base64 encoded.
    static func script(publicKeyBase64 key: String) -> String {
        let head = #"""
            #!/bin/bash
            rec() { l=$1; n=$2; shift 2; out=$("$@" 2>&1 </dev/null); rc=$?
              echo "SD1 $l: rc=$rc ($*)"
              printf '%s\n' "$out" | tail -n "$n" | sed "s|^|SD1 $l:   |"
              return $rc; }
            echo "SD1 0: start $(date -u +%FT%TZ) $(. /etc/os-release; echo "$PRETTY_NAME") kernel $(uname -r) user $(id -un)"
            rec 1-apt-update 3 sudo apt-get update
            rec 2-install 4 sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y openssh-server
            rec 2-version 2 dpkg-query -W -f='${Package} ${Version}\n' openssh-server
            rec 3-hostkeys 3 sudo ssh-keygen -A
            mkdir -p /home/agent/.ssh && chmod 700 /home/agent/.ssh
            """#
        let tail = #"""
            chmod 600 /home/agent/.ssh/authorized_keys
            chown -R agent:agent /home/agent/.ssh
            rec 4-authkeys 3 ls -la /home/agent/.ssh/authorized_keys
            if grep -qE '^[[:space:]]*Subsystem[[:space:]]+sftp' /etc/ssh/sshd_config; then
              sudo sed -i -E 's|^([[:space:]]*Subsystem[[:space:]]+sftp.*)$|# \1|' /etc/ssh/sshd_config
              echo "SD1 5: commented the default Subsystem sftp line"
            fi
            printf '%s\n' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' \
              'PermitRootLogin no' 'AllowUsers agent' 'AllowAgentForwarding no' \
              'AllowTcpForwarding no' 'X11Forwarding no' 'Subsystem sftp internal-sftp' \
              | sudo tee /etc/ssh/sshd_config.d/aviary-sd1.conf >/dev/null
            rec 5-conf 10 cat /etc/ssh/sshd_config.d/aviary-sd1.conf
            rec 6-mkdir 2 sudo mkdir -p /run/sshd
            rec 6-test 4 sudo /usr/sbin/sshd -t
            if ! rec 7-systemctl 4 sudo systemctl restart ssh; then
              rec 7-direct 4 sudo /usr/sbin/sshd
            fi
            sleep 2
            rec 8-listen 4 sh -c 'ss -ltnp | grep :22'
            echo "SD1 END: $(date -u +%FT%TZ)"
            """#
        let write =
            "echo \(key) | base64 -d >/home/agent/.ssh/authorized_keys\n"
        return head + "\n" + write + tail
    }

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data((plain + Self.open).utf8).write(to: file)
        defer { try? Data(plain.utf8).write(to: file) }

        // The Mac side: a free port and a fresh key, inside the scenario's own folder.
        let work = session.layout.base.appendingPathComponent("sd1", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let keyPath = work.appendingPathComponent("id_ed25519").path
        let knownHosts = work.appendingPathComponent("known_hosts").path
        let port = try Self.freePort()
        let keygen = try runCommand(
            "/usr/bin/ssh-keygen",
            ["-q", "-t", "ed25519", "-N", "", "-C", "aviary-sd1", "-f", keyPath])
        checks.expect(keygen.status == 0, "SD1", "ssh-keygen made a key", measured: keygen.output)
        let publicKey = try Data(contentsOf: URL(fileURLWithPath: keyPath + ".pub"))
        print("  info SD1: Mac port \(port), key \(keyPath)")

        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "-p", "\(port):22", "--", "-c", loop],
            mode: .pipes)
        let guest = RootKit.Guest(session: session, run: run)
        run.send(
            "sr() { n=$1; shift; rm -f /tmp/sr$n.rc /tmp/sr$n.out; "
                + "( sudo \"$@\" </dev/null >/tmp/sr$n.out 2>&1; echo $? >/tmp/sr$n.rc ) & }\n")
        run.send(
            "srwait() { n=0; while [ ! -s /tmp/sr$1.rc ] && [ $n -lt 1500 ]; do sleep 0.1; "
                + "n=$((n+1)); done; echo \"SR-$1:$(cat /tmp/sr$1.rc 2>/dev/null)/"
                + "$(tr '\\n' ' ' </tmp/sr$1.out 2>/dev/null)\"; }\n")
        _ = try await guest.ask("echo SETUP:ok", key: "SETUP")

        guest.start(1, "true")
        let request = try await RootKit.expectRequest(guest, checks, containing: "true")
        try await guest.answer(request, "session")
        let granted = try await guest.finish(1)
        checks.expect(
            granted.status == "0", "SD1", "sudo true runs after the answer session",
            measured: "\(granted.status) \(granted.words)")

        let script = Self.script(publicKeyBase64: publicKey.base64EncodedString())
        let encoded = Data(script.utf8).base64EncodedString()
        let size = try await guest.ask(
            "echo \(encoded) | base64 -d >/tmp/sd1.sh; echo WROTE:$(wc -c </tmp/sd1.sh)",
            key: "WROTE")
        print("  info SD1: script of \(size) bytes in the guest")
        let mark = run.bytes.count
        run.send("bash /tmp/sd1.sh </dev/null 2>&1; echo SD1-EXIT:$?\n")
        let began = ContinuousClock.now
        var ended = false
        var answered = 0
        while ContinuousClock.now - began < Self.scriptLimit, run.exited == nil {
            if run.text(after: mark).contains("SD1-EXIT:") {
                ended = true
                break
            }
            if let more = try await guest.open().first {
                try await guest.answer(more, "session")
                answered += 1
                print("  info SD1: answered a later root request: \(more.reason)")
            }
            try await Task.sleep(for: .seconds(2))
        }
        let seconds = (ContinuousClock.now - began) / .seconds(1)
        let output = run.text(after: mark)
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
            .filter { $0.hasPrefix("SD1") }
        print("  SD1 lines (\(lines.count), \(Int(seconds)) s, later root answers \(answered)):")
        for line in lines { print("    \(line)") }
        let scriptEnded = ended && lines.contains { $0.hasPrefix("SD1 END:") }
        checks.expect(
            scriptEnded, "SD1", "the SD-1 script ran to its end",
            measured: ended ? "ended after \(Int(seconds)) s" : String(output.suffix(600)))

        if scriptEnded {
            try Self.macChecks(
                checks, work: work, key: keyPath, knownHosts: knownHosts, port: port)
        }

        if scriptEnded, let minutes = Self.holdMinutes(host.environment) {
            try await Self.hold(
                minutes: minutes, work: work, port: port, guest: guest, run: run)
        }

        run.closeInput()
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        print("  guest shell ended: \(status)")

        let database = session.layout.dataRoot.appendingPathComponent("aviary.sqlite").path
        let rows = try runCommand(
            "/usr/bin/sqlite3",
            [
                "-readonly", "-separator", "|", database,
                "SELECT coalesce(json_extract(attrs,'$.host'),''), "
                    + "coalesce(json_extract(attrs,'$.status'),''), kind "
                    + "FROM events WHERE kind IN ('net','blocked') ORDER BY ts, id;",
            ])
        let records = rows.output.split(whereSeparator: \.isNewline).map {
            $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        }.filter { $0.count == 3 }
        let seen = Dictionary(grouping: records, by: { "\($0[2]) \($0[0]) \($0[1])" })
            .mapValues(\.count).sorted { $0.key < $1.key }
        print("  gateway records (kind host status: count), \(records.count) in all:")
        for (key, count) in seen { print("    \(key): \(count)") }

        try checks.finish()
    }

    // MARK: Mac side

    /// Binds 127.0.0.1:0, reads the port, closes the socket.
    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ScenarioFailure("SD1: no socket") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw ScenarioFailure("SD1: bind failed, errno \(errno)") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else { throw ScenarioFailure("SD1: getsockname failed") }
        let port = Int(UInt16(bigEndian: address.sin_port))
        guard port >= 1024 else { throw ScenarioFailure("SD1: port \(port) is below 1024") }
        return port
    }

    /// The hold time in minutes: a whole number from 1 to 120, or nil.
    static func holdMinutes(_ environment: [String: String]) -> Int? {
        let value =
            environment["AVIARY_SD1_HOLD_MINUTES"]
            ?? ProcessInfo.processInfo.environment["AVIARY_SD1_HOLD_MINUTES"]
        guard let value, let minutes = Int(value), (1...120).contains(minutes) else { return nil }
        return minutes
    }

    static func macChecks(
        _ checks: Checks, work: URL, key: String, knownHosts: String, port: Int
    ) throws {
        func options(portFlag: String) -> [String] {
            [
                "-i", key, portFlag, "\(port)", "-o", "IdentitiesOnly=yes",
                "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=\(knownHosts)",
                "-o", "BatchMode=yes", "-o", "ConnectTimeout=30",
            ]
        }
        // A: login and a command.
        let a = try runCommand(
            "/usr/bin/ssh",
            options(portFlag: "-p") + [
                "agent@127.0.0.1", "id -un; uname -m; test -d /home/agent && echo HOME-OK",
            ])
        let aLines = a.output.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        checks.expect(
            a.status == 0 && aLines.contains("agent") && aLines.contains("HOME-OK"), "SD1",
            "check A: ssh key login runs a command", measured: "\(a.status) \(a.output)")

        // B: sftp put and get.
        let put = work.appendingPathComponent("put.txt")
        let got = work.appendingPathComponent("got.txt")
        let content = "aviary sd1 \(UUID().uuidString)\n"
        try Data(content.utf8).write(to: put)
        try? FileManager.default.removeItem(at: got)
        let batch = work.appendingPathComponent("sftp-batch.txt")
        try Data("put \(put.path) /tmp/sd1-put.txt\nget /tmp/sd1-put.txt \(got.path)\n".utf8)
            .write(to: batch)
        let b = try runCommand(
            "/usr/bin/sftp",
            options(portFlag: "-P") + ["-b", batch.path, "agent@127.0.0.1"])
        let back = try? String(contentsOf: got, encoding: .utf8)
        checks.expect(
            b.status == 0 && back == content, "SD1", "check B: sftp put and get, same contents",
            measured: "\(b.status) \(b.output)")

        // C: a password login is refused.
        let c = try runCommand(
            "/usr/bin/ssh",
            [
                "-p", "\(port)", "-o", "PubkeyAuthentication=no",
                "-o", "PreferredAuthentications=password", "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
                "-o", "ConnectTimeout=30", "agent@127.0.0.1", "true",
            ])
        checks.expect(
            c.status != 0, "SD1", "check C: a password login is refused",
            measured: "\(c.status) \(c.output)")

        // Info: versions.
        let local = try runCommand("/usr/bin/ssh", ["-V"])
        let version = local.output.trimmingCharacters(in: .whitespacesAndNewlines)
        print("  info SD1: Mac ssh: \(version)")
        let remote = try runCommand(
            "/usr/bin/ssh",
            options(portFlag: "-p") + [
                "agent@127.0.0.1", "dpkg-query -W -f='${Package} ${Version}\\n' openssh-server",
            ])
        print("  info SD1: guest: \(remote.output.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    /// Writes the ssh config, waits, then prints which Claude files the guest holds (names only).
    static func hold(
        minutes: Int, work: URL, port: Int, guest: RootKit.Guest, run: DrivenProgram
    ) async throws {
        let stop = work.appendingPathComponent("stop")
        try? FileManager.default.removeItem(at: stop)
        let config = """
            Host aviary-sd1
              HostName 127.0.0.1
              Port \(port)
              User agent
              IdentityFile \(work.path)/id_ed25519
              IdentitiesOnly yes
              UserKnownHostsFile \(work.path)/known_hosts
              StrictHostKeyChecking accept-new
              ConnectTimeout 120

            """
        let configFile = work.appendingPathComponent("ssh_config")
        try Data(config.utf8).write(to: configFile)
        print("  SD1 HOLD: ssh config at \(configFile.path):")
        for line in config.split(whereSeparator: \.isNewline) { print("  SD1 HOLD: \(line)") }
        print(
            "  SD1 HOLD: add this to ~/.ssh/config yourself, connect Claude Desktop to aviary-sd1, "
                + "the run stops in \(minutes) minutes or when the file \(stop.path) exists")
        let began = ContinuousClock.now
        while ContinuousClock.now - began < .seconds(minutes * 60), run.exited == nil,
            !FileManager.default.fileExists(atPath: stop.path)
        {
            if let more = try await guest.open().first {
                try await guest.answer(more, "session")
                print("  info SD1: answered a root request during the hold: \(more.reason)")
            }
            // A run with no terminal input or output for 60 s goes on standby and closes its
            // forwarded ports (StandbyClock, ruling M1); a forwarded connection is no activity.
            // One empty command keeps it awake for the hold.
            run.send(":\n")
            try await Task.sleep(for: .seconds(5))
        }
        guard run.exited == nil else { return }
        let mark = run.bytes.count
        run.send("ls -la /home/agent/.claude /home/agent/.claude/remote 2>&1 | head -40\n")
        run.send(
            "find /home/agent/.claude /home/agent/.config -maxdepth 3 -newer /tmp/sd1.sh "
                + "-type f 2>/dev/null | head -60\n")
        run.send("ps -eo user,pid,comm | grep -iE 'claude|node' | grep -v grep | head\n")
        run.send("echo SD1-DIAG-END\n")
        let waited = ContinuousClock.now
        while ContinuousClock.now - waited < .seconds(60), run.exited == nil {
            if run.text(after: mark).contains("SD1-DIAG-END") { break }
            try await Task.sleep(for: .seconds(1))
        }
        print("  SD1 HOLD: guest listing after the hold:")
        for line in run.text(after: mark).split(whereSeparator: \.isNewline) {
            print("    \(line)")
        }
    }
}
