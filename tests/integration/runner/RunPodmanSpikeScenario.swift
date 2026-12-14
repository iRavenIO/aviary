import Foundation

// Spike SK-1 (docs/plans/remaining-tasks.md, "SK-1"), temporary. One run with the bash agent in
// Open network mode. The harness answers the root request "session", then one guest script
// installs Podman and Compose, starts two containers and prints every measurement as a line
// `SK1 <step>: ...`. A failing step is a finding, not a scenario failure: the scenario passes
// when the script ran to its end. Everything happens in the scenario's own root.

/// `sk1-podman-spike`: Podman, Compose and registry pulls in a run's VM, measured.
struct PodmanSpikeScenario: HostScenario {
    let info = ScenarioInfo(
        name: "sk1-podman-spike", task: 0, boots: true,
        summary: "Spike SK-1: install Podman and Compose in a run, pull through the gateway, "
            + "run two containers, print every measurement (temporary)",
        steps: RunKit.steps + [
            "Start a run with a bash agent in Open network mode; answer the root request session",
            "Run the SK-1 script in the guest; it prints SK1 lines and continues on failure",
            "Print the SK1 lines and the hosts the gateway recorded for the run",
            RunKit.end,
        ],
        downloads: "Ubuntu packages and two container images, in the VM, through the gateway",
        vmBoots: "1 run after the setup")

    private static let open = """

        run:
          network:
            mode: open
        """

    private static let scriptLimit = Duration.seconds(30 * 60)

    /// The guest script. Each step prints `SK1 <step>: rc=<code> (<command>)` and the last lines
    /// of its output, each prefixed with `SK1 <step>:`.
    static let script = #"""
        #!/bin/bash
        last=""
        rec() { l=$1; n=$2; shift 2; out=$("$@" 2>&1 </dev/null); rc=$?; last=$out
          echo "SK1 $l: rc=$rc ($*)"
          printf '%s\n' "$out" | tail -n "$n" | sed "s|^|SK1 $l:   |"
          return $rc; }
        echo "SK1 0: start $(date -u +%FT%TZ) $(. /etc/os-release; echo "$PRETTY_NAME") kernel $(uname -r) user $(id -un)"
        rec 1-df-before 3 df -h /
        rec 1-apt-update 4 sudo apt-get update
        rec 1-install 6 sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y podman podman-docker uidmap slirp4netns fuse-overlayfs
        rec 1-versions 10 dpkg-query -W -f='${Package} ${Version} ${Installed-Size}KiB\n' podman podman-docker uidmap slirp4netns fuse-overlayfs
        rec 1-df-after 3 df -h /
        rec 2-policy 8 apt-cache policy docker-compose-v2
        if apt-cache policy docker-compose-v2 | grep -q 'Candidate: [0-9]'; then
          rec 2-install 4 sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y docker-compose-v2
          rec 2-package 2 dpkg-query -W -f='${Package} ${Version} ${Installed-Size}KiB\n' docker-compose-v2
          rec 2-files 10 sh -c 'dpkg -L docker-compose-v2 | grep -E "bin/|cli-plugins"'
        else
          echo "SK1 2: docker-compose-v2 has no install candidate"
        fi
        rec 2-docker-compose 3 docker compose version
        rec 2-podman-compose 3 podman compose version
        rec 2-df-after 3 df -h /
        rec 3-id 2 id agent
        rec 3-subuid 4 grep agent /etc/subuid /etc/subgid
        rec 3-loginctl 20 loginctl show-user agent
        rec 3-systemctl-user 3 systemctl --user is-system-running
        rec 3-linger 3 sudo loginctl enable-linger agent
        sleep 3
        rec 3-loginctl-after 5 loginctl show-user agent --property=Linger --property=State --property=RuntimePath
        echo "SK1 3-env: XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-unset} DBUS_SESSION_BUS_ADDRESS=${DBUS_SESSION_BUS_ADDRESS:-unset}"
        if [ -z "$XDG_RUNTIME_DIR" ] && [ -d "/run/user/$(id -u)" ]; then
          export XDG_RUNTIME_DIR="/run/user/$(id -u)"
          echo "SK1 3-env: set XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR"
        fi
        rec 3-systemctl-user-after 3 systemctl --user is-system-running
        rec 3-socket-enable 5 systemctl --user enable --now podman.socket
        sock="$XDG_RUNTIME_DIR/podman/podman.sock"
        if [ ! -S "$sock" ]; then
          echo "SK1 3-socket: no systemd socket at $sock; fallback podman system service"
          [ -n "$XDG_RUNTIME_DIR" ] || export XDG_RUNTIME_DIR="/tmp/podman-run-$(id -u)"
          mkdir -p "$XDG_RUNTIME_DIR/podman"
          sock="$XDG_RUNTIME_DIR/podman/podman.sock"
          nohup podman system service --time=0 "unix://$sock" >/tmp/sk1-service.log 2>&1 </dev/null &
          for i in $(seq 1 50); do [ -S "$sock" ] && break; sleep 0.2; done
        fi
        echo "SK1 3-socket: path=$sock exists=$([ -S "$sock" ] && echo yes || echo no)"
        export DOCKER_HOST="unix://$sock"
        echo "SK1 3-socket: DOCKER_HOST=$DOCKER_HOST"
        rec 3-ping 2 curl -s --unix-socket "$sock" http://d/_ping
        rec 4-driver 2 podman info --format '{{.Store.GraphDriverName}}'
        rec 4-host 2 podman info --format 'rootless={{.Host.Security.Rootless}} network={{.Host.NetworkBackend}} cgroups={{.Host.CgroupsVersion}} runtime={{.Host.OCIRuntime.Name}}'
        rec 4-registries 20 sh -c "grep -vE '^[[:space:]]*(#|$)' /etc/containers/registries.conf; ls /etc/containers/registries.conf.d/"
        rec 4-pull 6 podman pull docker.io/library/alpine:latest
        pull=$?
        pulled=$last
        rec 6-ca-files 10 ls -la /usr/local/share/ca-certificates/
        rec 6-ca-env 6 sh -c 'env | grep -E "^(SSL_CERT_FILE|CURL_CA_BUNDLE|NODE_EXTRA_CA_CERTS|REQUESTS_CA_BUNDLE|GIT_SSL_CAINFO)="'
        if [ $pull -eq 0 ]; then
          echo "SK1 6: the pull worked with the system store; no certs.d needed"
        elif printf '%s' "$pulled" | grep -qiE 'x509|certificate|tls'; then
          echo "SK1 6: TLS error on the pull:"
          printf '%s\n' "$pulled" | grep -iE 'x509|certificate|tls' | head -n 5 | sed 's|^|SK1 6:   |'
          ca=$(ls /usr/local/share/ca-certificates/*.crt 2>/dev/null | head -n 1)
          [ -n "$ca" ] || ca=/etc/ssl/certs/ca-certificates.crt
          echo "SK1 6: CA source $ca"
          for h in docker.io registry-1.docker.io production.cloudflare.docker.com; do
            sudo mkdir -p "/etc/containers/certs.d/$h" && sudo cp "$ca" "/etc/containers/certs.d/$h/ca.crt"
          done
          if rec 6-retry 6 podman pull docker.io/library/alpine:latest; then
            echo "SK1 6: certs.d with $ca worked"
          else
            echo "SK1 6: certs.d with $ca did not work"
          fi
        else
          echo "SK1 6: the pull failed without a TLS error"
        fi
        mkdir -p /tmp/sk1 && cd /tmp/sk1 || echo "SK1 5: no /tmp/sk1"
        printf 'services:\n  web:\n    image: nginx:alpine\n    ports:\n      - "8080:80"\n  cache:\n    image: redis:alpine\n' > compose.yaml
        if ! rec 5-up 15 docker compose up -d; then
          plugin=/usr/libexec/docker/cli-plugins/docker-compose
          [ -x "$plugin" ] && rec 5-up-plugin 15 "$plugin" up -d
        fi
        rec 5-ps 6 docker ps
        sleep 3
        rec 5-curl 2 curl -s --noproxy '*' -o /dev/null -w '%{http_code}' http://localhost:8080
        rec 5-free 3 free -m
        rec 5-stats 4 podman stats --no-stream --format '{{.Name}} {{.MemUsage}}'
        rec 5-images 6 podman images
        if ! rec 5-down 6 docker compose down; then
          [ -x "${plugin:-}" ] && rec 5-down-plugin 6 "$plugin" down
        fi
        rec 5-df-end 3 df -h /
        echo "SK1 END: $(date -u +%FT%TZ)"
        """#

    func runHosted(_ host: HostContext) async throws {
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        try Data((plain + Self.open).utf8).write(to: file)
        defer { try? Data(plain.utf8).write(to: file) }

        let loop = "while IFS= read -r cmd; do eval \"$cmd\"; done"
        let run = try session.spawn(
            ["run", "--wait-image", "--no-banner", "--", "-c", loop], mode: .pipes)
        let guest = RootKit.Guest(session: session, run: run)
        run.send(
            "sr() { n=$1; shift; rm -f /tmp/sr$n.rc /tmp/sr$n.out; "
                + "( sudo \"$@\" </dev/null >/tmp/sr$n.out 2>&1; echo $? >/tmp/sr$n.rc ) & }\n")
        run.send(
            "srwait() { n=0; while [ ! -s /tmp/sr$1.rc ] && [ $n -lt 1500 ]; do sleep 0.1; "
                + "n=$((n+1)); done; echo \"SR-$1:$(cat /tmp/sr$1.rc 2>/dev/null)/"
                + "$(tr '\\n' ' ' </tmp/sr$1.out 2>/dev/null)\"; }\n")
        _ = try await guest.ask("echo SETUP:ok", key: "SETUP")

        // The root grant for the session.
        guest.start(1, "true")
        let request = try await RootKit.expectRequest(guest, checks, containing: "true")
        try await guest.answer(request, "session")
        let granted = try await guest.finish(1)
        checks.expect(
            granted.status == "0", "SK1", "sudo true runs after the answer session",
            measured: "\(granted.status) \(granted.words)")

        // The script, written in one line and run with its input closed.
        let encoded = Data(Self.script.utf8).base64EncodedString()
        let size = try await guest.ask(
            "echo \(encoded) | base64 -d >/tmp/sk1.sh; echo WROTE:$(wc -c </tmp/sk1.sh)",
            key: "WROTE")
        print("  info SK1: script of \(size) bytes in the guest")
        let mark = run.bytes.count
        run.send("bash /tmp/sk1.sh </dev/null 2>&1; echo SK1-EXIT:$?\n")
        let began = ContinuousClock.now
        var ended = false
        var answered = 0
        while ContinuousClock.now - began < Self.scriptLimit, run.exited == nil {
            if run.text(after: mark).contains("SK1-EXIT:") {
                ended = true
                break
            }
            // A later root request, if the grant does not cover it: answer it the same way.
            if let more = try await guest.open().first {
                try await guest.answer(more, "session")
                answered += 1
                print("  info SK1: answered a later root request: \(more.reason)")
            }
            try await Task.sleep(for: .seconds(2))
        }
        let seconds = (ContinuousClock.now - began) / .seconds(1)
        let output = run.text(after: mark)
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
            .filter { $0.hasPrefix("SK1") }
        print("  SK1 lines (\(lines.count), \(Int(seconds)) s, later root answers \(answered)):")
        for line in lines { print("    \(line)") }
        checks.expect(
            ended && lines.contains { $0.hasPrefix("SK1 END:") }, "SK1",
            "the SK-1 script ran to its end",
            measured: ended ? "ended after \(Int(seconds)) s" : String(output.suffix(600)))

        run.closeInput()
        let status = try await run.waitForExit(timeout: RunKit.exitLimit)
        print("  guest shell ended: \(status)")

        // The hosts the gateway recorded for the run.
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
}
