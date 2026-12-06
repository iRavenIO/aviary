import AviaryKit
import AviaryTelemetry
import Foundation
import Synchronization
import Testing
import Virtualization

@testable import AviaryVM

/// Files and handles for one configuration, in a temporary folder.
private final class VMFixture {
    let folder: URL
    let rootDisk: URL
    let seedDisk: URL
    let consolePipe = Pipe()
    let socketPair: NetworkSocketPair

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-linuxconfig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        rootDisk = folder.appendingPathComponent("disk.raw")
        seedDisk = folder.appendingPathComponent("seed.iso")
        try Self.makeSparseFile(rootDisk, bytes: 64 * 1024 * 1024)
        try Self.makeSparseFile(seedDisk, bytes: 1024 * 1024)
        socketPair = try NetworkSocketPair()
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    func efiStore(_ name: String = "efi-vars") -> URL {
        folder.appendingPathComponent(name)
    }

    func request(
        _ role: LinuxVMRole,
        rosetta: Bool = false,
        sharedFolder: URL? = nil,
        efiName: String = "efi-vars"
    ) throws -> LinuxVMRequest {
        LinuxVMRequest(
            role: role,
            cpuCount: 2,
            memorySize: 4 * 1024 * 1024 * 1024,
            rootDisk: rootDisk,
            efiVariableStore: efiStore(efiName),
            seedDisk: role == .baseBuild ? seedDisk : nil,
            rosetta: rosetta,
            sharedFolder: sharedFolder,
            consoleOutput: consolePipe.fileHandleForWriting,
            network: try socketPair.vmFileHandle()
        )
    }

    /// A plain folder for the `share` device.
    func shareFolder() throws -> URL {
        let url = folder.appendingPathComponent("share", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func makeSparseFile(_ url: URL, bytes: UInt64) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: bytes)
        try handle.close()
    }
}

/// A builder that never calls the framework's `validate()`, so inspection is tested alone, and
/// that reports Rosetta as the test asks.
private func builder(
    rosetta: VZLinuxRosettaAvailability = .installed
) -> LinuxConfig {
    LinuxConfig(rosettaAvailability: { rosetta }, validator: { _ in })
}

private let rosettaInstalled = VZLinuxRosettaDirectoryShare.availability == .installed

private func expectError(
    _ code: AviaryError.Code,
    containing text: String,
    _ body: () throws -> Void
) {
    do {
        try body()
        Issue.record("expected \(code.rawValue), got no error")
    } catch let error as AviaryError {
        #expect(error.code == code)
        #expect(error.message.contains(text), "message: \(error.message)")
    } catch {
        Issue.record("expected an AviaryError, got \(error)")
    }
}

private func rules(
    _ config: VZVirtualMachineConfiguration,
    _ role: LinuxVMRole,
    rosetta: Bool = false
) -> Set<ConfigViolation.Rule> {
    let expectation = ConfigInspection.Expectation(role: role, rosetta: rosetta)
    return Set(ConfigInspection.violations(of: config, expecting: expectation).map(\.rule))
}

@Suite struct LinuxConfigTests {
    // MARK: Each 8.2 row on the built object

    @Test(arguments: LinuxVMRole.allCases)
    func everyRowOfSection82(role: LinuxVMRole) throws {
        let fixture = try VMFixture()
        let built = try builder().make(try fixture.request(role))
        let config = built.configuration

        // Platform: generic, with a new machine identifier.
        let platform = try #require(config.platform as? VZGenericPlatformConfiguration)
        #expect(platform.machineIdentifier.dataRepresentation == built.machineIdentifier)
        #expect(!platform.isNestedVirtualizationEnabled)

        // Boot: EFI with a variable store per VM, created at the given path.
        let loader = try #require(config.bootLoader as? VZEFIBootLoader)
        let store = try #require(loader.variableStore)
        #expect(store.url.standardizedFileURL == fixture.efiStore().standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: fixture.efiStore().path))

        // CPU and memory, with the balloon.
        #expect(config.cpuCount == 2)
        #expect(config.memorySize == 4 * 1024 * 1024 * 1024)
        #expect(config.memoryBalloonDevices.count == 1)
        #expect(
            config.memoryBalloonDevices.first
                is VZVirtioTraditionalMemoryBalloonDeviceConfiguration
        )

        // Root disk: virtio block over a disk image, writable, cached and fsync (B14).
        let rootDevice = try #require(
            config.storageDevices.first as? VZVirtioBlockDeviceConfiguration
        )
        let root = try #require(rootDevice.attachment as? VZDiskImageStorageDeviceAttachment)
        #expect(root.url.standardizedFileURL == fixture.rootDisk.standardizedFileURL)
        #expect(!root.isReadOnly)
        #expect(root.cachingMode == .cached)
        #expect(root.synchronizationMode == .fsync)

        // Seed: read-only, base builds only (B13).
        if role == .baseBuild {
            #expect(config.storageDevices.count == 2)
            let seedDevice = try #require(
                config.storageDevices.last as? VZVirtioBlockDeviceConfiguration
            )
            let seed = try #require(seedDevice.attachment as? VZDiskImageStorageDeviceAttachment)
            #expect(seed.url.standardizedFileURL == fixture.seedDisk.standardizedFileURL)
            #expect(seed.isReadOnly)
        } else {
            #expect(config.storageDevices.count == 1)
        }

        // Share: none in M1 without Rosetta.
        #expect(config.directorySharingDevices.isEmpty)

        // Network: one virtio device on a file handle, a locally administered MAC.
        #expect(config.networkDevices.count == 1)
        let network = try #require(
            config.networkDevices.first as? VZVirtioNetworkDeviceConfiguration
        )
        #expect(network.attachment is VZFileHandleNetworkDeviceAttachment)
        #expect(network.macAddress.isLocallyAdministeredAddress)
        #expect(network.macAddress.isUnicastAddress)
        #expect(network.macAddress.string == built.macAddress)

        // Control, entropy, console.
        #expect(config.socketDevices.count == 1)
        #expect(config.socketDevices.first is VZVirtioSocketDeviceConfiguration)
        #expect(config.entropyDevices.count == 1)
        #expect(config.entropyDevices.first is VZVirtioEntropyDeviceConfiguration)
        #expect(config.serialPorts.count == 1)
        let console = try #require(
            config.serialPorts.first as? VZVirtioConsoleDeviceSerialPortConfiguration
        )
        #expect(console.attachment is VZFileHandleSerialPortAttachment)

        // Nothing else.
        #expect(config.graphicsDevices.isEmpty)
        #expect(config.keyboards.isEmpty)
        #expect(config.pointingDevices.isEmpty)
        #expect(config.audioDevices.isEmpty)
        #expect(config.usbControllers.isEmpty)
        #expect(config.consoleDevices.isEmpty)

        #expect(ConfigInspection.violations(of: config, expecting: built.expectation).isEmpty)
        #expect(built.summary.contains("caching=cached"))
        #expect(built.summary.contains("synchronization=fsync"))
        #expect(built.summary.contains("balloon=1"))
    }

    @Test func twoConfigurationsDifferInMachineIdentifierAndMAC() throws {
        let fixture = try VMFixture()
        let first = try builder().make(try fixture.request(.run, efiName: "efi-1"))
        let second = try builder().make(try fixture.request(.run, efiName: "efi-2"))
        #expect(first.machineIdentifier != second.machineIdentifier)
        #expect(first.macAddress != second.macAddress)
        #expect(first.efiVariableStore != second.efiVariableStore)
    }

    @Test func theLocallyAdministeredBitIsSet() throws {
        let fixture = try VMFixture()
        for index in 0..<16 {
            let built = try builder().make(try fixture.request(.run, efiName: "efi-\(index)"))
            let device = try #require(built.configuration.networkDevices.first)
            let firstOctet = device.macAddress.ethernetAddress.octet.0
            #expect(firstOctet & 0x02 == 0x02, "locally administered bit in \(built.macAddress)")
            #expect(firstOctet & 0x01 == 0, "multicast bit in \(built.macAddress)")
        }
    }

    // MARK: Shares (MC-2)

    @Test(arguments: [LinuxVMRole.goldenBuild, .baseBuild])
    func aBuildConfigurationWithAShareIsRefused(role: LinuxVMRole) throws {
        let fixture = try VMFixture()
        let request = try fixture.request(role, sharedFolder: fixture.folder)
        expectError(.shareRefused, containing: "MC-2") {
            _ = try builder().make(request)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.efiStore().path))
    }

    @Test func onlyARunAndAnImageSessionMayShare() {
        #expect(LinuxVMRole.run.mayShare)
        #expect(LinuxVMRole.imageSession.mayShare)
        #expect(!LinuxVMRole.goldenBuild.mayShare)
        #expect(!LinuxVMRole.baseBuild.mayShare)
        #expect(LinuxVMRole.imageSession.isBuild)
        #expect(!LinuxVMRole.run.isBuild)
    }

    @Test func anImageSessionShareHasOneReadWriteDeviceAndNoRosetta() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let built = try builder().make(
            try fixture.request(.imageSession, rosetta: true, sharedFolder: share))
        let devices = built.configuration.directorySharingDevices
        #expect(devices.count == 1)
        let device = try #require(devices.first as? VZVirtioFileSystemDeviceConfiguration)
        #expect(device.tag == "share")
        let single = try #require(device.share as? VZSingleDirectoryShare)
        #expect(!single.directory.isReadOnly)
        #expect(built.expectation.wantsWorkspaceShare)
        #expect(!built.expectation.wantsRosettaShare, "a build VM never gets Rosetta")
        #expect(
            ConfigInspection.violations(of: built.configuration, expecting: built.expectation)
                .isEmpty)
    }

    /// The inspection is the second check of MC-2: a configuration with the workspace share is
    /// a violation for the build VMs from a script, whatever the builder did.
    @Test(arguments: [LinuxVMRole.goldenBuild, .baseBuild])
    func theInspectionRefusesAShareOnAScriptBuild(role: LinuxVMRole) throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let built = try builder().make(try fixture.request(.run, sharedFolder: share))
        let forged = ConfigInspection.Expectation(role: role, rosetta: false, shareFolder: share)
        #expect(!forged.wantsWorkspaceShare)
        let found = ConfigInspection.violations(of: built.configuration, expecting: forged)
        #expect(found.contains { $0.description.contains("file system devices") })
    }

    @Test func anImageSessionWithASeedIsRefused() throws {
        let fixture = try VMFixture()
        var request = try fixture.request(.imageSession)
        request.seedDisk = fixture.seedDisk
        expectError(.internal, containing: "seed disk") {
            _ = try builder().make(request)
        }
    }

    @Test func aRunShareHasOneReadWriteSingleDirectoryDeviceWithTagShare() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let built = try builder().make(try fixture.request(.run, sharedFolder: share))
        let devices = built.configuration.directorySharingDevices
        #expect(devices.count == 1)
        let device = try #require(devices.first as? VZVirtioFileSystemDeviceConfiguration)
        #expect(device.tag == "share")
        let single = try #require(device.share as? VZSingleDirectoryShare)
        #expect(!single.directory.isReadOnly)
        #expect(
            single.directory.url.resolvingSymlinksInPath()
                == share.resolvingSymlinksInPath())
        #expect(built.expectation.wantsWorkspaceShare)
        #expect(
            ConfigInspection.violations(of: built.configuration, expecting: built.expectation)
                .isEmpty)
    }

    @Test(.enabled(if: rosettaInstalled, "Rosetta is not installed on this Mac"))
    func aRunMayHaveTheShareAndRosettaAndNothingElse() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let built = try builder().make(
            try fixture.request(.run, rosetta: true, sharedFolder: share))
        #expect(built.configuration.directorySharingDevices.count == 2)
        #expect(
            ConfigInspection.violations(of: built.configuration, expecting: built.expectation)
                .isEmpty)
    }

    @Test func aShareThatIsALinkOrMissingIsRefused() throws {
        let fixture = try VMFixture()
        let real = try fixture.shareFolder()
        let link = fixture.folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        for bad in [link, fixture.folder.appendingPathComponent("missing"), fixture.rootDisk] {
            let request = try fixture.request(.run, sharedFolder: bad)
            expectError(.shareRefused, containing: "not a plain folder") {
                _ = try builder().make(request)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.efiStore().path))
    }

    // MARK: Inspection of share devices (MC-2), negative tests

    private func shareDevice(
        tag: String, folder: URL, readOnly: Bool
    ) -> VZVirtioFileSystemDeviceConfiguration {
        let device = VZVirtioFileSystemDeviceConfiguration(tag: tag)
        device.share = VZSingleDirectoryShare(
            directory: VZSharedDirectory(url: folder, readOnly: readOnly))
        return device
    }

    private func shareRules(
        _ config: VZVirtualMachineConfiguration, _ role: LinuxVMRole, folder: URL?
    ) -> Set<ConfigViolation.Rule> {
        let expectation = ConfigInspection.Expectation(
            role: role, rosetta: false, shareFolder: folder)
        return Set(ConfigInspection.violations(of: config, expecting: expectation).map(\.rule))
    }

    @Test func inspectionRefusesAShareOnABuildVM() throws {
        for role in [LinuxVMRole.goldenBuild, .baseBuild] {
            let fixture = try VMFixture()
            let share = try fixture.shareFolder()
            let config = try builder().make(try fixture.request(role)).configuration
            config.directorySharingDevices = [
                shareDevice(tag: "share", folder: share, readOnly: false)
            ]
            #expect(shareRules(config, role, folder: nil) == [.share])
            // Even when the expectation names a folder, a build VM wants none.
            #expect(shareRules(config, role, folder: share) == [.share])
        }
    }

    @Test func inspectionRefusesAShareWhenNoneWasRequested() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let config = try builder().make(try fixture.request(.run)).configuration
        config.directorySharingDevices = [shareDevice(tag: "share", folder: share, readOnly: false)]
        #expect(shareRules(config, .run, folder: nil) == [.share])
    }

    @Test func inspectionRefusesASecondShare() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let config = try builder().make(try fixture.request(.run, sharedFolder: share))
            .configuration
        config.directorySharingDevices = [
            shareDevice(tag: "share", folder: share, readOnly: false),
            shareDevice(tag: "share", folder: share, readOnly: false),
        ]
        #expect(shareRules(config, .run, folder: share) == [.share])
        config.directorySharingDevices = [
            shareDevice(tag: "share", folder: share, readOnly: false),
            shareDevice(tag: "extra", folder: share, readOnly: false),
        ]
        #expect(shareRules(config, .run, folder: share) == [.share])
    }

    @Test func inspectionRefusesAnotherTag() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let config = try builder().make(try fixture.request(.run, sharedFolder: share))
            .configuration
        config.directorySharingDevices = [shareDevice(tag: "host", folder: share, readOnly: false)]
        #expect(shareRules(config, .run, folder: share) == [.share])
    }

    @Test func inspectionRefusesAReadOnlyShare() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let config = try builder().make(try fixture.request(.run, sharedFolder: share))
            .configuration
        config.directorySharingDevices = [shareDevice(tag: "share", folder: share, readOnly: true)]
        #expect(shareRules(config, .run, folder: share) == [.share])
    }

    @Test func inspectionRefusesAShareOverAnotherFolder() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let config = try builder().make(try fixture.request(.run, sharedFolder: share))
            .configuration
        // The project root or the home folder instead of vms/<id>/share/.
        config.directorySharingDevices = [
            shareDevice(
                tag: "share", folder: FileManager.default.homeDirectoryForCurrentUser,
                readOnly: false)
        ]
        #expect(shareRules(config, .run, folder: share) == [.share])
    }

    @Test func inspectionRefusesAMultipleDirectoryShare() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let config = try builder().make(try fixture.request(.run, sharedFolder: share))
            .configuration
        let device = VZVirtioFileSystemDeviceConfiguration(tag: "share")
        device.share = VZMultipleDirectoryShare(directories: [
            "a": VZSharedDirectory(url: share, readOnly: false)
        ])
        config.directorySharingDevices = [device]
        #expect(shareRules(config, .run, folder: share) == [.share])
    }

    @Test func aRunWithAShareRequestedButNoDeviceIsRefused() throws {
        let fixture = try VMFixture()
        let share = try fixture.shareFolder()
        let config = try builder().make(try fixture.request(.run)).configuration
        #expect(shareRules(config, .run, folder: share) == [.share])
    }

    // MARK: Rosetta

    @Test(.enabled(if: rosettaInstalled, "Rosetta is not installed on this Mac"))
    func aRunWithRosettaHasExactlyTheRosettaShare() throws {
        let fixture = try VMFixture()
        let built = try builder().make(try fixture.request(.run, rosetta: true))
        let devices = built.configuration.directorySharingDevices
        #expect(devices.count == 1)
        let device = try #require(devices.first as? VZVirtioFileSystemDeviceConfiguration)
        #expect(device.tag == "rosetta")
        #expect(device.share is VZLinuxRosettaDirectoryShare)
        #expect(built.expectation.wantsRosettaShare)
        #expect(
            ConfigInspection.violations(of: built.configuration, expecting: built.expectation)
                .isEmpty)
    }

    @Test func aRunWithoutRosettaHasNoFileSystemDevice() throws {
        let fixture = try VMFixture()
        let built = try builder().make(try fixture.request(.run, rosetta: false))
        #expect(built.configuration.directorySharingDevices.isEmpty)
    }

    @Test(arguments: [LinuxVMRole.goldenBuild, .baseBuild])
    func aBuildConfigurationNeverHasRosetta(role: LinuxVMRole) throws {
        let fixture = try VMFixture()
        // Rosetta reported as missing: a build must not even ask for it.
        let built = try builder(rosetta: .notInstalled).make(
            try fixture.request(role, rosetta: true)
        )
        #expect(built.configuration.directorySharingDevices.isEmpty)
        #expect(!built.expectation.wantsRosettaShare)
    }

    @Test func rosettaNotInstalledRefusesTheStart() throws {
        let fixture = try VMFixture()
        let request = try fixture.request(.run, rosetta: true)
        expectError(.invalidState, containing: "Rosetta is not installed") {
            _ = try builder(rosetta: .notInstalled).make(request)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.efiStore().path))
    }

    @Test func rosettaNotSupportedRefusesTheStart() throws {
        let fixture = try VMFixture()
        let request = try fixture.request(.run, rosetta: true)
        expectError(.invalidState, containing: "does not support Rosetta") {
            _ = try builder(rosetta: .notSupported).make(request)
        }
    }

    // MARK: Inspection of hand-made objects

    @Test(arguments: LinuxVMRole.allCases)
    func inspectionFlagsANATAttachment(role: LinuxVMRole) throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(role)).configuration
        let nat = VZVirtioNetworkDeviceConfiguration()
        nat.attachment = VZNATNetworkDeviceAttachment()
        nat.macAddress = VZMACAddress.randomLocallyAdministered()
        config.networkDevices = [nat]
        #expect(rules(config, role) == [.network])
        let details = ConfigInspection.violations(
            of: config,
            expecting: .init(role: role, rosetta: false)
        ).map(\.detail)
        #expect(details.contains { $0.contains("NAT") }, "\(details)")
    }

    @Test func inspectionFlagsASecondNetworkDevice() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run)).configuration
        let extra = VZVirtioNetworkDeviceConfiguration()
        extra.attachment = VZFileHandleNetworkDeviceAttachment(
            fileHandle: try fixture.socketPair.vmFileHandle()
        )
        extra.macAddress = VZMACAddress.randomLocallyAdministered()
        config.networkDevices.append(extra)
        #expect(rules(config, .run) == [.network])
    }

    @Test func inspectionFlagsAUniversallyAdministeredMAC() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run)).configuration
        let device = try #require(config.networkDevices.first)
        device.macAddress = try #require(VZMACAddress(string: "00:11:22:33:44:55"))
        #expect(rules(config, .run) == [.macAddress])
    }

    @Test(arguments: LinuxVMRole.allCases)
    func inspectionFlagsASharedDirectory(role: LinuxVMRole) throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(role)).configuration
        let device = VZVirtioFileSystemDeviceConfiguration(tag: "share")
        device.share = VZSingleDirectoryShare(
            directory: VZSharedDirectory(url: fixture.folder, readOnly: false)
        )
        config.directorySharingDevices = [device]
        #expect(rules(config, role) == [.share])
        // Even on a run VM whose image asks for Rosetta, a shared folder is refused.
        if role == .run {
            #expect(rules(config, role, rosetta: true) == [.share])
        }
    }

    @Test(.enabled(if: rosettaInstalled, "Rosetta is not installed on this Mac"))
    func inspectionFlagsTheRosettaShareUnderAnotherTag() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run, rosetta: true)).configuration
        let device = VZVirtioFileSystemDeviceConfiguration(tag: "other")
        device.share = try VZLinuxRosettaDirectoryShare()
        config.directorySharingDevices = [device]
        let found = ConfigInspection.violations(
            of: config,
            expecting: .init(role: .run, rosetta: true)
        )
        #expect(found.map(\.rule) == [.share])
        #expect(found.first?.detail.contains("tag other") == true)
    }

    @Test func inspectionFlagsAnotherShareTypeUnderTheRosettaTag() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run)).configuration
        let device = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
        device.share = VZMultipleDirectoryShare(directories: [
            "home": VZSharedDirectory(url: fixture.folder, readOnly: true)
        ])
        config.directorySharingDevices = [device]
        let found = ConfigInspection.violations(
            of: config,
            expecting: .init(role: .run, rosetta: true)
        )
        #expect(found.map(\.rule) == [.share])
        #expect(found.first?.detail.contains("not Rosetta") == true)
    }

    @Test(.enabled(if: rosettaInstalled, "Rosetta is not installed on this Mac"))
    func inspectionFlagsTheRosettaShareOnABuildVM() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.goldenBuild)).configuration
        let device = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
        device.share = try VZLinuxRosettaDirectoryShare()
        config.directorySharingDevices = [device]
        #expect(rules(config, .goldenBuild, rosetta: true) == [.share])
        // And on a run VM whose image does not ask for it.
        #expect(rules(config, .run, rosetta: false) == [.share])
    }

    @Test func inspectionWantsTheRosettaShareWhenTheImageAsksForIt() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run)).configuration
        #expect(rules(config, .run, rosetta: true) == [.share])
    }

    @Test func inspectionFlagsOtherRootDiskModes() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run)).configuration
        let spec82 = try VZDiskImageStorageDeviceAttachment(
            url: fixture.rootDisk,
            readOnly: false,
            cachingMode: .automatic,
            synchronizationMode: .none
        )
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: spec82)]
        let found = ConfigInspection.violations(
            of: config, expecting: .init(role: .run, rosetta: false))
        #expect(found.map(\.rule) == [.storage, .storage])
        #expect(found.contains { $0.detail.contains("automatic") })
        #expect(found.contains { $0.detail.contains("none") })
    }

    @Test func inspectionFlagsAWritableSeedAndASeedOutsideBaseBuilds() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.baseBuild)).configuration
        let writableSeed = try VZDiskImageStorageDeviceAttachment(
            url: fixture.seedDisk,
            readOnly: false
        )
        let root = try #require(config.storageDevices.first)
        config.storageDevices = [root, VZVirtioBlockDeviceConfiguration(attachment: writableSeed)]
        #expect(rules(config, .baseBuild) == [.storage])

        let golden = try builder().make(try fixture.request(.goldenBuild, efiName: "efi-g"))
        let seed = try VZDiskImageStorageDeviceAttachment(url: fixture.seedDisk, readOnly: true)
        golden.configuration.storageDevices.append(
            VZVirtioBlockDeviceConfiguration(attachment: seed))
        #expect(rules(golden.configuration, .goldenBuild) == [.storage])
        #expect(rules(golden.configuration, .run) == [.storage])
    }

    @Test func inspectionFlagsForbiddenDevices() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run)).configuration
        config.graphicsDevices = [VZVirtioGraphicsDeviceConfiguration()]
        #expect(rules(config, .run) == [.forbiddenDevice])
        config.graphicsDevices = []
        config.keyboards = [VZUSBKeyboardConfiguration()]
        #expect(rules(config, .run) == [.forbiddenDevice])
        config.keyboards = []
        config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        #expect(rules(config, .run) == [.forbiddenDevice])
        config.pointingDevices = []
        config.audioDevices = [VZVirtioSoundDeviceConfiguration()]
        #expect(rules(config, .run) == [.forbiddenDevice])
        config.audioDevices = []
        config.usbControllers = [VZXHCIControllerConfiguration()]
        #expect(rules(config, .run) == [.forbiddenDevice])
        config.usbControllers = []
        config.consoleDevices = [VZVirtioConsoleDeviceConfiguration()]
        #expect(rules(config, .run) == [.forbiddenDevice])
        config.consoleDevices = []
        #expect(rules(config, .run).isEmpty)
    }

    @Test func inspectionFlagsMissingRequiredDevices() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run)).configuration
        config.entropyDevices = []
        config.memoryBalloonDevices = []
        config.socketDevices = []
        config.serialPorts = []
        let found = ConfigInspection.violations(
            of: config, expecting: .init(role: .run, rosetta: false))
        #expect(found.count == 4)
        #expect(Set(found.map(\.rule)) == [.requiredDevice])
    }

    @Test func inspectionFlagsNestedVirtualization() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run)).configuration
        let platform = try #require(config.platform as? VZGenericPlatformConfiguration)
        guard VZGenericPlatformConfiguration.isNestedVirtualizationSupported else { return }
        platform.isNestedVirtualizationEnabled = true
        #expect(rules(config, .run) == [.platform])
    }

    @Test func inspectionFlagsAMissingBootLoader() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.run)).configuration
        config.bootLoader = nil
        #expect(rules(config, .run) == [.bootLoader])
        config.bootLoader = VZEFIBootLoader()
        #expect(rules(config, .run) == [.bootLoader])
    }

    @Test func anyViolationRefusesWithAnInternalError() throws {
        let fixture = try VMFixture()
        let config = try builder().make(try fixture.request(.goldenBuild)).configuration
        config.networkDevices = []
        expectError(.internal, containing: "network") {
            try ConfigInspection.check(config, expecting: .init(role: .goldenBuild, rosetta: false))
        }
    }

    // MARK: Seed, variable store, limits, validate

    @Test func onlyABaseBuildGetsASeed() throws {
        let fixture = try VMFixture()
        var golden = try fixture.request(.goldenBuild)
        golden.seedDisk = fixture.seedDisk
        expectError(.internal, containing: "seed") { _ = try builder().make(golden) }
        var run = try fixture.request(.run)
        run.seedDisk = fixture.seedDisk
        expectError(.internal, containing: "seed") { _ = try builder().make(run) }
        var base = try fixture.request(.baseBuild)
        base.seedDisk = nil
        expectError(.internal, containing: "seed") { _ = try builder().make(base) }
    }

    @Test func anExistingVariableStoreIsRefused() throws {
        let fixture = try VMFixture()
        FileManager.default.createFile(atPath: fixture.efiStore().path, contents: Data([1]))
        let request = try fixture.request(.run)
        expectError(.internal, containing: "already exists") { _ = try builder().make(request) }
        #expect(FileManager.default.contents(atPath: fixture.efiStore().path) == Data([1]))
    }

    @Test func cpuAndMemoryAreClampedToTheFrameworkLimits() throws {
        let minCPU = VZVirtualMachineConfiguration.minimumAllowedCPUCount
        let maxCPU = VZVirtualMachineConfiguration.maximumAllowedCPUCount
        let minMemory = VZVirtualMachineConfiguration.minimumAllowedMemorySize
        let maxMemory = VZVirtualMachineConfiguration.maximumAllowedMemorySize
        #expect(LinuxConfig.clampedCPUCount(0) == minCPU)
        #expect(LinuxConfig.clampedCPUCount(100_000) == maxCPU)
        #expect(LinuxConfig.clampedCPUCount(2) == 2)
        #expect(LinuxConfig.clampedMemorySize(1) == minMemory)
        #expect(LinuxConfig.clampedMemorySize(UInt64.max) == maxMemory)
        let fourGiB: UInt64 = 4 * 1024 * 1024 * 1024
        #expect(LinuxConfig.clampedMemorySize(fourGiB + 12_345) == fourGiB)

        let fixture = try VMFixture()
        var request = try fixture.request(.run)
        request.cpuCount = 100_000
        request.memorySize = UInt64.max
        let built = try builder().make(request)
        #expect(built.configuration.cpuCount == maxCPU)
        #expect(built.configuration.memorySize == maxMemory)
    }

    @Test func validateRunsOnEveryConfigurationAndAFailureRefuses() throws {
        let fixture = try VMFixture()
        let calls = Mutex(0)
        let counting = LinuxConfig(
            rosettaAvailability: { .installed },
            validator: { _ in
                calls.withLock { $0 += 1 }
            })
        _ = try counting.make(try fixture.request(.run, efiName: "efi-a"))
        _ = try counting.make(try fixture.request(.baseBuild, efiName: "efi-b"))
        #expect(calls.withLock { $0 } == 2)

        struct Refusal: Error {}
        let failing = LinuxConfig(
            rosettaAvailability: { .installed },
            validator: { _ in
                throw Refusal()
            })
        let request = try fixture.request(.run, efiName: "efi-c")
        expectError(.internal, containing: "not valid") { _ = try failing.make(request) }
        #expect(!FileManager.default.fileExists(atPath: fixture.efiStore("efi-c").path))
    }

    /// The default builder calls the framework's own `validate()`. That call needs the
    /// virtualization entitlement, which this unsigned test process lacks, so here it refuses
    /// with the entitlement message and removes the new variable store. The cases where the
    /// framework accepts each role belong to the entitled runner of task 20.
    @Test(arguments: LinuxVMRole.allCases)
    func theDefaultBuilderCallsTheFrameworksValidate(role: LinuxVMRole) throws {
        let fixture = try VMFixture()
        let request = try fixture.request(role)
        do {
            _ = try LinuxConfig().make(request)
        } catch {
            #expect(error.code == .internal)
            #expect(error.message.contains("entitlement"), "message: \(error.message)")
            #expect(!FileManager.default.fileExists(atPath: fixture.efiStore().path))
        }
    }
}

/// Premium plan 1.9: only an image session VM, of the build VMs, gets channels that open shells.
@Suite("Guest kind of a role") struct GuestKindOfRoleTests {
    @Test func onlyTheImageSessionOfTheBuildRolesOpensShells() {
        #expect(VMManager.guestKind(of: .run) == .run)
        #expect(VMManager.guestKind(of: .imageSession) == .session)
        #expect(VMManager.guestKind(of: .goldenBuild) == .build)
        #expect(VMManager.guestKind(of: .baseBuild) == .build)
    }
}
