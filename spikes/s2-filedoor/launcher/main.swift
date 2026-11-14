// Spike 2 launcher. Throwaway code.
//
// The spike 1 launcher plus:
// - one virtio-fs device, tag "share", over a read-write VZSingleDirectoryShare
//   (--share, optional so the prepare boot can run without it);
// - root disk defaults of amendment B14 (cached, fsync), still switchable;
// - console markers: a guest line "S2 HOST <verb> <id> <guest_ns> <args>" makes
//   the launcher act on the share and log its own timestamps (see README.md);
// - a heartbeat that logs free disk and the load average of the Mac and stops
//   the VM when free disk falls below --min-free-gb (default 6).

import CoreServices
import CryptoKit
import Foundation
import Virtualization

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
usage: s2-launcher --disk F --seed F --efi-vars F --console-log F --netstack F --netstack-log F --mac M
                   [--share DIR] [--cpus 2] [--memory-mb 4096] [--timeout 600]
                   [--disk-cache cached|automatic|uncached] [--disk-sync fsync|full|none]
                   [--balloon on|off] [--min-free-gb 6]
"""

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("s2-launcher: \(msg)\n\(usage)\n".utf8))
    exit(2)
}

// Arguments: --name value pairs only.
var opts: [String: String] = [:]
var argIterator = CommandLine.arguments.dropFirst().makeIterator()
while let name = argIterator.next() {
    guard name.hasPrefix("--"), let value = argIterator.next() else { fail("bad argument \(name)") }
    opts[String(name.dropFirst(2))] = value
}
func need(_ key: String) -> String {
    guard let value = opts[key] else { fail("missing --\(key)") }
    return value
}

let diskPath = need("disk")
let seedPath = need("seed")
let efiPath = need("efi-vars")
let consoleLogPath = need("console-log")
let netstackPath = need("netstack")
let netstackLogPath = need("netstack-log")
let macString = need("mac")
guard let cpus = Int(opts["cpus"] ?? "2"),
      let memoryMB = UInt64(opts["memory-mb"] ?? "4096"),
      let timeoutSeconds = Double(opts["timeout"] ?? "600"),
      let minFreeGB = Double(opts["min-free-gb"] ?? "6")
else { fail("bad number in --cpus, --memory-mb, --timeout or --min-free-gb") }
let diskCache = opts["disk-cache"] ?? "cached"
let diskSync = opts["disk-sync"] ?? "fsync"
let balloon = opts["balloon"] ?? "on"

// The share root, resolved once. Marker paths are checked against it.
var shareRoot: String? = nil
if let path = opts["share"] {
    guard let resolved = realpath(path, nil) else { fail("share \(path): \(String(cString: strerror(errno)))") }
    shareRoot = String(cString: resolved)
    free(resolved)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: shareRoot!, isDirectory: &isDirectory), isDirectory.boolValue else {
        fail("share \(path) is not a folder")
    }
}

// Log: every line goes to stdout and the console log, with seconds since
// the VM was started. Call only on the main queue.
FileManager.default.createFile(atPath: consoleLogPath, contents: nil)
let consoleLog: FileHandle = FileHandle(forWritingAtPath: consoleLogPath) ?? { fail("cannot open \(consoleLogPath)") }()
var startTime: CFAbsoluteTime = 0
func emit(_ text: String) {
    let elapsed = startTime == 0 ? 0 : CFAbsoluteTimeGetCurrent() - startTime
    let line = String(format: "[%8.3f] %@\n", elapsed, text)
    consoleLog.write(Data(line.utf8))
    print(line, terminator: "")
}
func note(_ text: String) { emit("host: \(text)") }

// Wall clock in nanoseconds, comparable with the guest's CLOCK_REALTIME up to an offset.
func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_REALTIME) }

// Free disk on the volume of the run folder, in GB, as df counts it.
let runFolder = (diskPath as NSString).deletingLastPathComponent
func freeGB() -> Double {
    var info = statfs()
    guard statfs(runFolder, &info) == 0 else { return -1 }
    return Double(info.f_bavail) * Double(info.f_bsize) / 1_000_000_000
}
func loadAverage() -> String {
    var load = [Double](repeating: 0, count: 3)
    _ = getloadavg(&load, 3)
    return String(format: "%.2f %.2f %.2f", load[0], load[1], load[2])
}
note(String(format: "mac: free_gb=%.2f load=%@ ncpu=%d", freeGB(), loadAverage(), ProcessInfo.processInfo.processorCount))
if freeGB() < minFreeGB { fail(String(format: "free disk %.2f GB is below %.0f GB", freeGB(), minFreeGB)) }

// The socket pair. vmEnd stays here, hostEnd goes to the netstack.
var fds: [Int32] = [0, 0]
guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else { fail("socketpair: \(String(cString: strerror(errno)))") }
let vmEnd = fds[0]
let hostEnd = fds[1]

func setBuffer(_ fd: Int32, _ option: Int32, _ size: Int32) {
    var value = size
    if setsockopt(fd, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<Int32>.size)) != 0 {
        note("setsockopt \(option) to \(size) failed: \(String(cString: strerror(errno)))")
    }
}
for fd in [vmEnd, hostEnd] {
    setBuffer(fd, SO_SNDBUF, 1 * 1024 * 1024)
    setBuffer(fd, SO_RCVBUF, 4 * 1024 * 1024)
}

// Start the netstack. It inherits only stdin, stdout, stderr and hostEnd.
var netstackPid: pid_t = 0
var netstackAlive = false
do {
    var actions: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&actions, 1, netstackLogPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    posix_spawn_file_actions_adddup2(&actions, 1, 2)
    posix_spawn_file_actions_addinherit_np(&actions, hostEnd)
    var attributes: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attributes)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
    let arguments = [netstackPath, "--fd", "\(hostEnd)", "--mac", macString]
    let cArguments: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
    let cEnvironment: [UnsafeMutablePointer<CChar>?] =
        ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    let rc = posix_spawn(&netstackPid, netstackPath, &actions, &attributes, cArguments, cEnvironment)
    guard rc == 0 else { fail("cannot start netstack: \(String(cString: strerror(rc)))") }
    netstackAlive = true
}
// Without this close the pair would stay open after the netstack dies.
close(hostEnd)
note("netstack started, pid \(netstackPid)")

func reapNetstack() {
    guard netstackAlive else { return }
    var status: Int32 = 0
    if waitpid(netstackPid, &status, WNOHANG) == netstackPid {
        netstackAlive = false
        note("netstack exited, raw status \(status)")
    }
}

func finish(_ code: Int32) -> Never {
    note(String(format: "exit %d: mac free_gb=%.2f load=%@", code, freeGB(), loadAverage()))
    if netstackAlive {
        kill(netstackPid, SIGKILL)
        var status: Int32 = 0
        waitpid(netstackPid, &status, 0)
    }
    exit(code)
}

// The VM, as in spec 8.2 without the control socket, with B14's disk settings.
let config = VZVirtualMachineConfiguration()
let consoleOut = Pipe()
do {
    let platform = VZGenericPlatformConfiguration()
    platform.machineIdentifier = VZGenericMachineIdentifier()
    config.platform = platform

    let boot = VZEFIBootLoader()
    boot.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: URL(fileURLWithPath: efiPath), options: [.allowOverwrite])
    config.bootLoader = boot

    config.cpuCount = cpus
    config.memorySize = memoryMB * 1024 * 1024
    if balloon != "off" {
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
    }

    let cachingMode: VZDiskImageCachingMode
    switch diskCache {
    case "cached": cachingMode = .cached
    case "uncached": cachingMode = .uncached
    case "automatic": cachingMode = .automatic
    default: fail("bad --disk-cache \(diskCache)")
    }
    let synchronizationMode: VZDiskImageSynchronizationMode
    switch diskSync {
    case "fsync": synchronizationMode = .fsync
    case "full": synchronizationMode = .full
    case "none": synchronizationMode = .none
    default: fail("bad --disk-sync \(diskSync)")
    }
    note("disk: cache=\(diskCache) sync=\(diskSync) balloon=\(balloon) cpus=\(cpus) memory_mb=\(memoryMB)")
    let disk = try VZDiskImageStorageDeviceAttachment(
        url: URL(fileURLWithPath: diskPath), readOnly: false, cachingMode: cachingMode, synchronizationMode: synchronizationMode)
    let seed = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: seedPath), readOnly: true)
    config.storageDevices = [
        VZVirtioBlockDeviceConfiguration(attachment: disk),
        VZVirtioBlockDeviceConfiguration(attachment: seed),
    ]

    if let root = shareRoot {
        try VZVirtioFileSystemDeviceConfiguration.validateTag("share")
        let fileSystem = VZVirtioFileSystemDeviceConfiguration(tag: "share")
        fileSystem.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: URL(fileURLWithPath: root), readOnly: false))
        config.directorySharingDevices = [fileSystem]
    }
    note("share: \(shareRoot ?? "none") tag=share read-write")

    guard let mac = VZMACAddress(string: macString) else { fail("bad MAC \(macString)") }
    let network = VZVirtioNetworkDeviceConfiguration()
    network.attachment = VZFileHandleNetworkDeviceAttachment(
        fileHandle: FileHandle(fileDescriptor: vmEnd, closeOnDealloc: false))
    network.macAddress = mac
    config.networkDevices = [network]

    config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

    let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
    serial.attachment = VZFileHandleSerialPortAttachment(
        fileHandleForReading: nil, fileHandleForWriting: consoleOut.fileHandleForWriting)
    config.serialPorts = [serial]

    try config.validate()
} catch {
    note("configuration failed: \(error)")
    finish(2)
}
note("configuration valid: \(config.networkDevices.count) network device, \(config.directorySharingDevices.count) file system device")

let vm = VZVirtualMachine(configuration: config)

final class Delegate: NSObject, VZVirtualMachineDelegate {
    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        note("vm: guest stopped")
        finish(0)
    }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        note("vm: stopped with error: \(error)")
        finish(1)
    }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, networkDevice: VZNetworkDevice, attachmentWasDisconnectedWithError error: Error) {
        note("vm: network attachment disconnected: \(error)")
    }
}
let delegate = Delegate()
vm.delegate = delegate

func stateName(_ state: VZVirtualMachine.State) -> String {
    switch state {
    case .stopped: return "stopped"
    case .running: return "running"
    case .paused: return "paused"
    case .error: return "error"
    case .starting: return "starting"
    case .pausing: return "pausing"
    case .resuming: return "resuming"
    case .stopping: return "stopping"
    case .saving: return "saving"
    case .restoring: return "restoring"
    @unknown default: return "unknown"
    }
}

// MARK: Host actions on the share, asked for by console markers.

// A path inside the share, from a relative marker path. The parent must
// resolve inside the share root; the last component is never followed.
func sharePath(_ rel: String) -> String? {
    guard let root = shareRoot, !rel.isEmpty, !rel.hasPrefix("/"),
          !rel.split(separator: "/").contains("..") else { return nil }
    let full = root + "/" + rel
    let parent = (full as NSString).deletingLastPathComponent
    guard let resolved = realpath(parent, nil) else { return nil }
    defer { free(resolved) }
    let parentReal = String(cString: resolved)
    guard parentReal == root || parentReal.hasPrefix(root + "/") else { return nil }
    return parentReal + "/" + (full as NSString).lastPathComponent
}

func errorText() -> String { String(cString: strerror(errno)).replacingOccurrences(of: " ", with: "_") }

func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if written <= 0 { return false }
        offset += written
    }
    return true
}

// Writes "<token>\n": in place (open with truncate) or to a temporary file renamed over the path.
func hostWrite(_ path: String, _ token: String, rename byRename: Bool) -> String {
    let bytes = Array((token + "\n").utf8)
    if !byRename {
        let fd = open(path, O_WRONLY | O_TRUNC | O_NOFOLLOW)
        if fd < 0 { return "error=open:\(errorText())" }
        defer { close(fd) }
        return writeAll(fd, bytes) ? "ok" : "error=write:\(errorText())"
    }
    let temporary = path + ".s2tmp"
    unlink(temporary)
    let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
    if fd < 0 { return "error=open:\(errorText())" }
    let ok = writeAll(fd, bytes)
    close(fd)
    if !ok { return "error=write:\(errorText())" }
    return Darwin.rename(temporary, path) == 0 ? "ok" : "error=rename:\(errorText())"
}

func readFile(_ path: String) -> Data? {
    let fd = open(path, O_RDONLY | O_NOFOLLOW)
    if fd < 0 { return nil }
    defer { close(fd) }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let count = read(fd, &buffer, buffer.count)
        if count < 0 { return nil }
        if count == 0 { return data }
        data.append(buffer, count: count)
    }
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func describe(_ path: String) -> String {
    var info = stat()
    if lstat(path, &info) != 0 { return "error=lstat:\(errorText())" }
    let kind: String
    switch info.st_mode & S_IFMT {
    case S_IFREG: kind = "file"
    case S_IFDIR: kind = "dir"
    case S_IFLNK: kind = "symlink"
    case S_IFIFO: kind = "fifo"
    case S_IFSOCK: kind = "socket"
    default: kind = "other"
    }
    var text = String(format: "type=%@ uid=%d gid=%d mode=%04o nlink=%d ino=%llu size=%lld flags=0x%x",
                      kind, info.st_uid, info.st_gid, info.st_mode & 0o7777, info.st_nlink,
                      info.st_ino, info.st_size, info.st_flags)
    if kind == "symlink" {
        var target = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink(path, &target, Int(PATH_MAX))
        if length >= 0 {
            target[length] = 0
            text += " target=\(String(cString: target))"
        }
    }
    return text
}

// The stat verb: one line for the path, and one per entry when it is a folder.
func hostStat(_ head: String, _ path: String) {
    note("\(head) \(describe(path))")
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
          let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }
    for name in names.sorted().prefix(64) {
        note("\(head) entry=\(name) \(describe(path + "/" + name))")
    }
    if names.count > 64 { note("\(head) entries=\(names.count), first 64 shown") }
}

// The watch verb: poll the file until its hash matches, and listen to FSEvents for it.
final class Watch {
    let path: String
    var fseventNs: UInt64 = 0
    var fseventFlags: UInt32 = 0
    var otherEvents = 0
    var firstOther = ""
    init(path: String) { self.path = path }
}
let fseventQueue = DispatchQueue(label: "s2.fsevents")
var watches: [Watch] = []  // kept alive for the whole run; main queue only

let fseventCallback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
    guard let info else { return }
    let arrived = nowNs()
    let watch = Unmanaged<Watch>.fromOpaque(info).takeUnretainedValue()
    let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
    for index in 0..<min(count, list.count) {
        if list[index].lowercased() == watch.path.lowercased() {
            if watch.fseventNs == 0 {
                watch.fseventNs = arrived
                watch.fseventFlags = flags[index]
            }
        } else {
            watch.otherEvents += 1
            if watch.firstOther.isEmpty { watch.firstOther = list[index] }
        }
    }
}

func hostWatch(_ head: String, _ path: String, _ expected: String) {
    let watch = Watch(path: path)
    watches.append(watch)
    var context = FSEventStreamContext(
        version: 0, info: Unmanaged.passUnretained(watch).toOpaque(), retain: nil, release: nil, copyDescription: nil)
    let flags = FSEventStreamCreateFlags(
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
    guard let stream = FSEventStreamCreate(
        kCFAllocatorDefault, fseventCallback, &context, [shareRoot!] as CFArray,
        FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.0, flags) else {
        note("\(head) error=FSEventStreamCreate")
        return
    }
    FSEventStreamSetDispatchQueue(stream, fseventQueue)
    let started = FSEventStreamStart(stream)
    let armed = nowNs()
    DispatchQueue.global(qos: .userInitiated).async {
        let deadline = DispatchTime.now() + 30
        var reads = 0
        var seen: UInt64 = 0
        while DispatchTime.now() < deadline {
            reads += 1
            if let data = readFile(path), sha256Hex(data) == expected {
                seen = nowNs()
                break
            }
            usleep(1000)
        }
        // FSEvents may come after the content is readable; wait for it up to the same deadline.
        while DispatchTime.now() < deadline, fseventQueue.sync(execute: { watch.fseventNs }) == 0 {
            usleep(10000)
        }
        var fseventNs: UInt64 = 0
        var fseventFlags: UInt32 = 0
        var others = 0
        var firstOther = ""
        fseventQueue.sync {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            fseventNs = watch.fseventNs
            fseventFlags = watch.fseventFlags
            others = watch.otherEvents
            firstOther = watch.firstOther
        }
        let line = "\(head) armed_ns=\(armed) stream_started=\(started) seen_ns=\(seen) reads=\(reads) "
            + "fsevent_ns=\(fseventNs) fsevent_flags=0x\(String(fseventFlags, radix: 16)) other_events=\(others)"
            + (firstOther.isEmpty ? "" : " first_other=\(firstOther)")
            + (seen == 0 ? " result=not-seen-in-30s" : "")
        DispatchQueue.main.async { note(line) }
    }
}

// "S2 HOST <verb> <id> <guest_ns> <args...>"
func handleMarker(_ text: Substring, arrived: UInt64) {
    let parts = text.split(separator: " ").map(String.init)
    guard parts.count >= 3 else {
        note("S2HOST bad marker: \(text)")
        return
    }
    let verb = parts[0]
    let args = Array(parts.dropFirst(3))
    let head = "S2HOST id=\(parts[1]) verb=\(verb) guest_ns=\(parts[2]) arrive_ns=\(arrived)"
    guard verb == "sync" || shareRoot != nil else {
        note("\(head) error=no-share")
        return
    }
    func path(_ index: Int) -> String? {
        guard index < args.count else { return nil }
        return sharePath(args[index])
    }
    switch verb {
    case "sync":
        note(head)
    case "write-inplace", "write-rename":
        guard args.count == 2, let target = path(0) else { note("\(head) error=bad-args"); return }
        let result = hostWrite(target, args[1], rename: verb == "write-rename")
        let done = nowNs()
        note("\(head) done_ns=\(done) path=\(args[0]) result=\(result)")
    case "hash":
        guard args.count == 1, let target = path(0) else { note("\(head) error=bad-args"); return }
        if let data = readFile(target) {
            note("\(head) done_ns=\(nowNs()) path=\(args[0]) size=\(data.count) sha256=\(sha256Hex(data))")
        } else {
            note("\(head) path=\(args[0]) error=read:\(errorText())")
        }
    case "stat":
        guard args.count == 1, let target = path(0) else { note("\(head) error=bad-args"); return }
        hostStat("\(head) path=\(args[0])", target)
    case "watch":
        guard args.count == 2, let target = path(0) else { note("\(head) error=bad-args"); return }
        hostWatch("\(head) path=\(args[0])", target, args[1].lowercased())
    default:
        note("\(head) error=unknown-verb")
    }
}

// Console lines, with the marker check.
var pending = Data()
func consume(_ data: Data) {
    let arrived = nowNs()
    pending.append(data)
    while let newline = pending.firstIndex(of: 0x0A) {
        let lineData = pending[pending.startIndex..<newline]
        pending.removeSubrange(pending.startIndex...newline)
        let line = String(decoding: lineData, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
        emit(line)
        if let marker = line.range(of: "S2 HOST ") {
            handleMarker(line[marker.upperBound...], arrived: arrived)
        }
    }
}
consoleOut.fileHandleForReading.readabilityHandler = { handle in
    let data = handle.availableData
    if data.isEmpty { return }
    DispatchQueue.main.async { consume(data) }
}

// A heartbeat: VM state, netstack, free disk and load of the Mac.
var stoppingForDisk = false
let heartbeat = DispatchSource.makeTimerSource(queue: .main)
heartbeat.schedule(deadline: .now() + 10, repeating: 10)
heartbeat.setEventHandler {
    reapNetstack()
    let free = freeGB()
    note(String(format: "vm state=%@ netstack=%@ mac_free_gb=%.2f load=%@",
                 stateName(vm.state), netstackAlive ? "alive" : "dead", free, loadAverage()))
    if free >= 0, free < minFreeGB, !stoppingForDisk {
        stoppingForDisk = true
        note(String(format: "STOP: free disk %.2f GB is below %.0f GB, stopping the VM", free, minFreeGB))
        if vm.canStop {
            vm.stop { error in
                note("vm: stopped for low disk\(error.map { ", error: \($0)" } ?? "")")
                finish(4)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { finish(4) }
    }
}
heartbeat.resume()

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let signalSources = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
        note("signal \(number), stopping")
        finish(130)
    }
    source.resume()
    return source
}

DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) {
    note("timeout after \(Int(timeoutSeconds)) s, vm state=\(stateName(vm.state))")
    finish(3)
}

startTime = CFAbsoluteTimeGetCurrent()
note("vm: starting at realtime_ns=\(nowNs())")
vm.start { result in
    switch result {
    case .success:
        note("vm: started")
    case .failure(let error):
        note("vm: start failed: \(error)")
        finish(1)
    }
}

dispatchMain()
