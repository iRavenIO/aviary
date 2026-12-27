// Boots one Linux VM without a network, until it powers off or the time is over. Only for vm.sh.
//
//   vm <disk> <seed> <console log> <minutes>
//
// Exit: 0 when the VM powered off by itself, 1 when it failed, 3 when the time was over.

import Foundation
import Virtualization

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data("vm: \(text)\n".utf8))
    exit(1)
}

let words = CommandLine.arguments
guard words.count == 5, let minutes = Double(words[4]) else {
    fail("usage: vm <disk> <seed> <console log> <minutes>")
}

final class Watcher: NSObject, VZVirtualMachineDelegate {
    func guestDidStop(_ machine: VZVirtualMachine) { exit(0) }
    func virtualMachine(_ machine: VZVirtualMachine, didStopWithError error: any Error) {
        fail(error.localizedDescription)
    }
}

func disk(_ path: String, readOnly: Bool) throws -> VZVirtioBlockDeviceConfiguration {
    VZVirtioBlockDeviceConfiguration(
        attachment: try VZDiskImageStorageDeviceAttachment(
            url: URL(fileURLWithPath: path), readOnly: readOnly, cachingMode: .cached,
            synchronizationMode: .fsync))
}

let watcher = Watcher()
let machine: VZVirtualMachine
do {
    let config = VZVirtualMachineConfiguration()
    config.cpuCount = 2
    config.memorySize = 2 << 30
    config.platform = VZGenericPlatformConfiguration()
    let boot = VZEFIBootLoader()
    boot.variableStore = try VZEFIVariableStore(
        creatingVariableStoreAt: URL(fileURLWithPath: words[1] + ".efi"), options: .allowOverwrite)
    config.bootLoader = boot
    config.storageDevices = [
        try disk(words[1], readOnly: false), try disk(words[2], readOnly: true),
    ]
    config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    // The device behind AF_VSOCK, so that a refusal comes from the filter and not from its absence.
    config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    guard FileManager.default.createFile(atPath: words[3], contents: nil),
        let log = FileHandle(forWritingAtPath: words[3])
    else { fail("cannot write \(words[3])") }
    let console = VZVirtioConsoleDeviceSerialPortConfiguration()
    console.attachment = VZFileHandleSerialPortAttachment(
        fileHandleForReading: nil, fileHandleForWriting: log)
    config.serialPorts = [console]
    try config.validate()
    machine = VZVirtualMachine(configuration: config)
} catch { fail(error.localizedDescription) }

machine.delegate = watcher
machine.start { result in
    if case .failure(let error) = result { fail(error.localizedDescription) }
}
DispatchQueue.main.asyncAfter(deadline: .now() + minutes * 60) {
    machine.stop { _ in exit(3) }
}
dispatchMain()
