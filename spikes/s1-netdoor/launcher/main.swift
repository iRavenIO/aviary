// Spike 1 launcher. Throwaway code.
//
// Boots one Linux VM whose only network device is one end of a datagram
// socket pair. The other end is handed to the netstack process, which this
// launcher starts and can kill on a console marker.

import Foundation
import Virtualization

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("s1-launcher: \(msg)\n".utf8))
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
let killMarker = opts["kill-on"]
let cpus = Int(opts["cpus"] ?? "2")!
let memoryMB = UInt64(opts["memory-mb"] ?? "4096")!
let timeoutSeconds = Double(opts["timeout"] ?? "600")!

// Log: every line goes to stdout and the console log, with seconds since
// the VM was started.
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
func getBuffer(_ fd: Int32, _ option: Int32) -> Int32 {
    var value: Int32 = 0
    var length = socklen_t(MemoryLayout<Int32>.size)
    getsockopt(fd, SOL_SOCKET, option, &value, &length)
    return value
}
for fd in [vmEnd, hostEnd] {
    setBuffer(fd, SO_SNDBUF, 1 * 1024 * 1024)
    setBuffer(fd, SO_RCVBUF, 4 * 1024 * 1024)
}
note("socket buffers: vm end snd=\(getBuffer(vmEnd, SO_SNDBUF)) rcv=\(getBuffer(vmEnd, SO_RCVBUF)), host end snd=\(getBuffer(hostEnd, SO_SNDBUF)) rcv=\(getBuffer(hostEnd, SO_RCVBUF))")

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
    var arguments = [netstackPath, "--fd", "\(hostEnd)", "--mac", macString]
    if let pcap = opts["pcap"] { arguments += ["--pcap", pcap] }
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
    if netstackAlive {
        kill(netstackPid, SIGKILL)
        var status: Int32 = 0
        waitpid(netstackPid, &status, 0)
    }
    exit(code)
}

// The VM, as in spec 8.2 without the share and the control socket.
let config = VZVirtualMachineConfiguration()
let consoleOut = Pipe()
let consoleIn = Pipe()
do {
    let platform = VZGenericPlatformConfiguration()
    platform.machineIdentifier = VZGenericMachineIdentifier()
    config.platform = platform

    let boot = VZEFIBootLoader()
    boot.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: URL(fileURLWithPath: efiPath), options: [.allowOverwrite])
    config.bootLoader = boot

    config.cpuCount = cpus
    config.memorySize = memoryMB * 1024 * 1024
    if opts["balloon"] != "off" {
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]
    }

    // Spec 8.2 says caching automatic, synchronization none. The options exist to test others.
    let cachingMode: VZDiskImageCachingMode
    switch opts["disk-cache"] ?? "automatic" {
    case "cached": cachingMode = .cached
    case "uncached": cachingMode = .uncached
    default: cachingMode = .automatic
    }
    let synchronizationMode: VZDiskImageSynchronizationMode
    switch opts["disk-sync"] ?? "none" {
    case "full": synchronizationMode = .full
    case "fsync": synchronizationMode = .fsync
    default: synchronizationMode = .none
    }
    note("disk: cache=\(opts["disk-cache"] ?? "automatic") sync=\(opts["disk-sync"] ?? "none") balloon=\(opts["balloon"] ?? "on")")
    let disk = try VZDiskImageStorageDeviceAttachment(
        url: URL(fileURLWithPath: diskPath), readOnly: false, cachingMode: cachingMode, synchronizationMode: synchronizationMode)
    let seed = try VZDiskImageStorageDeviceAttachment(url: URL(fileURLWithPath: seedPath), readOnly: true)
    config.storageDevices = [
        VZVirtioBlockDeviceConfiguration(attachment: disk),
        VZVirtioBlockDeviceConfiguration(attachment: seed),
    ]

    guard let mac = VZMACAddress(string: macString) else { fail("bad MAC \(macString)") }
    let network = VZVirtioNetworkDeviceConfiguration()
    network.attachment = VZFileHandleNetworkDeviceAttachment(
        fileHandle: FileHandle(fileDescriptor: vmEnd, closeOnDealloc: false))
    network.macAddress = mac
    config.networkDevices = [network]

    config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

    let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
    serial.attachment = VZFileHandleSerialPortAttachment(
        fileHandleForReading: opts["console-input"] == "pipe" ? consoleIn.fileHandleForReading : nil,
        fileHandleForWriting: consoleOut.fileHandleForWriting)
    config.serialPorts = [serial]

    try config.validate()
} catch {
    note("configuration failed: \(error)")
    finish(2)
}
note("configuration valid: \(config.networkDevices.count) network device, attachment \(type(of: config.networkDevices[0].attachment!))")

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

// Console lines, with the kill marker check.
var pending = Data()
var killed = false
func consume(_ data: Data) {
    pending.append(data)
    while let newline = pending.firstIndex(of: 0x0A) {
        let lineData = pending[pending.startIndex..<newline]
        pending.removeSubrange(pending.startIndex...newline)
        let line = String(decoding: lineData, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
        emit(line)
        if let marker = killMarker, !killed, line.contains(marker) {
            killed = true
            kill(netstackPid, SIGKILL)
            var status: Int32 = 0
            waitpid(netstackPid, &status, 0)
            netstackAlive = false
            note("KILLED netstack pid \(netstackPid) with SIGKILL on marker, raw status \(status)")
        }
    }
}
consoleOut.fileHandleForReading.readabilityHandler = { handle in
    let data = handle.availableData
    if data.isEmpty { return }
    DispatchQueue.main.async { consume(data) }
}

// A heartbeat that shows the VM state and whether the netstack lives.
let heartbeat = DispatchSource.makeTimerSource(queue: .main)
heartbeat.schedule(deadline: .now() + 10, repeating: 10)
heartbeat.setEventHandler {
    reapNetstack()
    note("vm state=\(stateName(vm.state)) netstack=\(netstackAlive ? "alive" : "dead")")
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
