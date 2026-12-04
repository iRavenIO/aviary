import AviaryKit
import AviaryTelemetry
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Shell terminals on the coordinator (ruling J2, amendment C35): Running runs only, at most 8
/// a run, closed with the run, never recorded, and an open shell keeps the run from standby.
@Suite struct RunShellTests {
    // MARK: Helpers

    private func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Bytes from `descriptor` within `timeout`: nil on timeout, empty at the end of the stream.
    private func readSome(_ descriptor: Int32, timeout: Int32 = 5000) -> [UInt8]? {
        var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, timeout) > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = buffer.withUnsafeMutableBytes {
            Darwin.read(descriptor, $0.baseAddress, $0.count)
        }
        return count <= 0 ? [] : Array(buffer.prefix(count))
    }

    /// True when the peer of `descriptor` closes within `timeout`; data before it is dropped.
    private func ends(_ descriptor: Int32, timeout: Int32 = 5000) -> Bool {
        while let chunk = readSome(descriptor, timeout: timeout) {
            if chunk.isEmpty { return true }
        }
        return false
    }

    private func encoded(_ frame: TerminalFrame, _ direction: TerminalDirection) throws -> [UInt8] {
        try frame.frame(direction: direction).encoded()
    }

    private func send(_ descriptor: Int32, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
    }

    /// Every file under `root` with its size: the record of a run.
    private func files(_ root: URL) -> [String: Int] {
        var result: [String: Int] = [:]
        let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        while let url = walker?.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { result[url.path] = values?.fileSize ?? 0 }
        }
        return result
    }

    private func finish(_ w: World, _ id: RunID) async {
        w.agentExits()
        _ = await w.coordinator.end(of: id)
    }

    // MARK: Opening

    @Test func aRunningRunGetsAShellThatRelaysAndRecordsNothing() async throws {
        let w = World()
        let started = try await w.startRunning()
        let channels = try #require(w.vms.firstChannels)
        let before = files(w.root)
        let events = w.records.hostEvents.withLock { $0 }

        let client = try await w.coordinator.openShell(started.runId, rows: 24, columns: 80)
        #expect(w.log.has("channels.openShell"))
        #expect(!w.log.has("relay.attach"))
        #expect(await w.coordinator.shellCount(started.runId) == 1)
        let guest = try #require(channels.shellGuests.withLock { $0.first })
        send(guest, try encoded(.data(Array("secret".utf8)), .fromGuest))
        let out = try #require(readSome(client.fileDescriptor))
        #expect(out == (try encoded(.data(Array("secret".utf8)), .fromGuest)))
        send(client.fileDescriptor, try encoded(.data(Array("ls\n".utf8)), .toGuest))
        #expect(readSome(guest) == (try encoded(.data(Array("ls\n".utf8)), .toGuest)))

        // Nothing of the shell reaches terminal.cast, the events or the trace.
        #expect(files(w.root) == before)
        #expect(w.records.hostEvents.withLock { $0 } == events)

        try client.close()
        #expect(ends(guest))
        #expect(await until { await w.coordinator.shellCount(started.runId) == 0 })
        Darwin.close(guest)
        await finish(w, started.runId)
    }

    /// Negative: an unknown run is notFound; a Starting or an ended run is refused; no guest
    /// connection is asked for.
    @Test func onlyARunningRunGetsAShell() async throws {
        let w = World()
        do {
            _ = try await w.coordinator.openShell(
                RunID(generator: ULIDGenerator()), rows: 24, columns: 80)
            Issue.record("an unknown run got a shell")
        } catch {
            #expect(error.code == .notFound)
        }

        w.vms.script.withLock { $0.helloAtOnce = false }
        let task = Task { try await w.startRunning() }
        while !w.log.has("channels.waitForHello") { try await Task.sleep(for: .milliseconds(5)) }
        let run = try #require(w.onlyRun)
        do {
            _ = try await w.coordinator.openShell(run.id, rows: 24, columns: 80)
            Issue.record("a Starting run got a shell")
        } catch {
            #expect(error.code == .invalidState)
        }
        try await w.coordinator.stop(run.id)
        _ = try? await task.value
        _ = await w.coordinator.end(of: run.id)
        do {
            _ = try await w.coordinator.openShell(run.id, rows: 24, columns: 80)
            Issue.record("an ended run got a shell")
        } catch {
            // The coordinator forgets an ended run; the service turns this into invalidState.
            #expect([.invalidState, .notFound].contains(error.code))
        }
        #expect(!w.log.has("channels.openShell"))
    }

    /// Negative: a size outside 1 to 1000 is refused before the guest is asked.
    @Test(arguments: [(0, 80), (24, 0), (1001, 80), (24, 1001), (-1, 80)])
    func aBadSizeIsRefused(_ size: (Int, Int)) async throws {
        let w = World()
        let started = try await w.startRunning()
        do {
            _ = try await w.coordinator.openShell(started.runId, rows: size.0, columns: size.1)
            Issue.record("a bad size got a shell")
        } catch {
            #expect(error.message == ShellLimits.sizeMessage)
        }
        #expect(!w.log.has("channels.openShell"))
        await finish(w, started.runId)
    }

    /// Negative: a guest on protocol 2 gets the exact message and holds no slot.
    @Test func aProtocolTwoGuestGetsTheRebuildMessage() async throws {
        let w = World()
        let started = try await w.startRunning()
        let channels = try #require(w.vms.firstChannels)
        channels.shellProtocol.withLock { $0 = 2 }
        do {
            _ = try await w.coordinator.openShell(started.runId, rows: 24, columns: 80)
            Issue.record("a protocol 2 guest got a shell")
        } catch {
            #expect(
                error.message
                    == "This run's image is older than shell terminals. Start the run again to rebuild it."
            )
        }
        #expect(await w.coordinator.shellCount(started.runId) == 0)
        await finish(w, started.runId)
    }

    // MARK: The count

    /// Negative: the ninth shell is refused; closing one lets a new one open.
    @Test func atMostEightShellsARun() async throws {
        let w = World()
        let started = try await w.startRunning()
        let channels = try #require(w.vms.firstChannels)
        var clients: [FileHandle] = []
        for _ in 0..<8 {
            clients.append(try await w.coordinator.openShell(started.runId, rows: 24, columns: 80))
        }
        do {
            _ = try await w.coordinator.openShell(started.runId, rows: 24, columns: 80)
            Issue.record("a ninth shell opened")
        } catch {
            #expect(error.code == .capacity)
        }
        #expect(w.log.count("channels.openShell") == 8)
        try clients[0].close()
        #expect(await until { await w.coordinator.shellCount(started.runId) == 7 })
        clients[0] = try await w.coordinator.openShell(started.runId, rows: 24, columns: 80)
        #expect(await w.coordinator.shellCount(started.runId) == 8)

        // The run's end closes every shell and frees the count.
        await finish(w, started.runId)
        let guests = channels.shellGuests.withLock { $0 }
        for guest in guests {
            #expect(ends(guest))
            Darwin.close(guest)
        }
        for client in clients { #expect(readSome(client.fileDescriptor) == []) }
        #expect(await w.coordinator.shellCount(started.runId) == 0)
    }

    /// Negative: eight opens at the same time and one more never pass the limit.
    @Test func concurrentOpensNeverPassTheLimit() async throws {
        let w = World()
        let started = try await w.startRunning()
        let id = started.runId
        let coordinator = w.coordinator
        let opened = await withTaskGroup(of: FileHandle?.self) { group in
            for _ in 0..<12 {
                group.addTask { try? await coordinator.openShell(id, rows: 24, columns: 80) }
            }
            var handles: [FileHandle] = []
            for await handle in group { if let handle { handles.append(handle) } }
            return handles
        }
        #expect(opened.count == 8)
        await finish(w, id)
        let channels = try #require(w.vms.firstChannels)
        for guest in channels.shellGuests.withLock({ $0 }) { Darwin.close(guest) }
    }

    // MARK: Standby

    /// An open shell keeps the run from standby by itself; Pause by hand still works; once the
    /// shell closes the run can go idle again.
    @Test func anOpenShellBlocksStandbyByItself() async throws {
        let time = StandbyTestClock()
        let w = World(standbyClock: time)
        let started = try await w.startRunning()
        let id = started.runId
        let client = try await w.coordinator.openShell(id, rows: 24, columns: 80)
        time.advance(by: .seconds(120))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!(await w.coordinator.isStandby(id)))

        try client.close()
        #expect(await until { await w.coordinator.shellCount(id) == 0 })
        #expect(
            await until {
                time.advance(by: .seconds(61))
                return await w.coordinator.isStandby(id)
            })
        _ = try await w.coordinator.openShell(id, rows: 24, columns: 80)
        // The open woke the run first.
        let lines = w.log.all
        let resume = try #require(lines.lastIndex(of: "vms.resumeStandby"))
        let open = try #require(lines.lastIndex(of: "channels.openShell"))
        #expect(resume < open)
        #expect(!(await w.coordinator.isStandby(id)))
        try await w.coordinator.pause(id)
        #expect(await w.coordinator.isStandby(id))
        await finish(w, id)
        let channels = try #require(w.vms.firstChannels)
        for guest in channels.shellGuests.withLock({ $0 }) { Darwin.close(guest) }
    }

    /// Review L7, negative: input to a shell of a paused run wakes the run before the guest gets
    /// it. The wake is the only thing recorded; the input is not.
    @Test func inputToAShellOfAPausedRunWakesItFirst() async throws {
        let w = World()
        let started = try await w.startRunning()
        let id = started.runId
        let channels = try #require(w.vms.firstChannels)
        let client = try await w.coordinator.openShell(id, rows: 24, columns: 80)
        let guest = try #require(channels.shellGuests.withLock { $0.first })
        try await w.coordinator.pause(id)
        #expect(await w.coordinator.isStandby(id))
        let paused = w.log.all.count

        let input = try encoded(.data(Array("ls\n".utf8)), .toGuest)
        send(client.fileDescriptor, input)
        #expect(readSome(guest) == input)
        // The wake came before the bytes reached the guest.
        #expect(w.log.all.dropFirst(paused).contains("vms.resumeStandby"))
        #expect(!(await w.coordinator.isStandby(id)))
        #expect(w.records.hostEvents.withLock { $0 } == ["standby", "wake"])

        try client.close()
        #expect(ends(guest))
        Darwin.close(guest)
        await finish(w, id)
    }
}
