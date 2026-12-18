import AviaryKit
import Foundation
import Virtualization

/// What a Linux VM is for. The role decides the seed disk and the file system devices.
public enum LinuxVMRole: String, Sendable, CaseIterable, Hashable {
    /// A VM booted from a finished image version (spec 8.8).
    case run
    /// A build VM of a Golden Image (spec 8.4): no share and no seed.
    case goldenBuild
    /// A build VM of a base image (spec 8.3): no share, and the read-only seed disk (B13).
    case baseBuild
    /// An image session VM (premium plan E, section 1.9): a build VM that a person shapes by
    /// hand in a root shell, with the project copy on the workspace share. It has a build row,
    /// the build network and its disk in the build folder, as the other build VMs.
    case imageSession

    /// True for every kind of build VM, the image session too.
    public var isBuild: Bool { self != .run }

    /// True for the roles that may get the workspace share: a run VM and an image session VM.
    /// MC-2: the two VMs that build an image from a script never get one.
    public var mayShare: Bool { self == .run || self == .imageSession }

    /// Words for messages.
    public var displayName: String {
        switch self {
        case .run: return "VM"
        case .goldenBuild: return "image build VM"
        case .baseBuild: return "base image build VM"
        case .imageSession: return "image session VM"
        }
    }
}

/// The inputs of one Linux VM configuration (spec 8.2). The caller owns the files and handles.
public struct LinuxVMRequest {
    public var role: LinuxVMRole
    /// From the effective `run.vm` values (spec 8.11); builds use Small (B7). Clamped here.
    public var cpuCount: Int
    /// Bytes. From the effective `run.vm` values (spec 8.11); builds use Small (B7). Clamped here.
    public var memorySize: UInt64
    /// The VM's RAW clone of the image version (spec 8.8 step 3, 8.4 step 3).
    public var rootDisk: URL
    /// Where the VM's new EFI variable store is created. No file may exist there yet.
    public var efiVariableStore: URL
    /// The cloud-init seed. Base builds only, attached read-only (B13).
    public var seedDisk: URL?
    /// `image.rosetta` of the image (spec 13.4). Only run VMs get the share; see `LinuxConfig`.
    public var rosetta: Bool
    /// The folder of the run VM's `share` device: `vms/<vm-id>/share/`, made by the manager.
    /// Refused for build VMs (MC-2).
    public var sharedFolder: URL?
    /// Direct mount (spec 9.12): the project root, the `workspace` entry of the `share` device.
    /// The other entries are `LinuxConfig.directOwnEntries` of `sharedFolder`. Run VMs only.
    public var directWorkspace: URL?
    /// Direct mount of several folders (desktop SSH plan, D5a): the roots, the entries `root0`,
    /// `root1`, ... of the `share` device, besides `LinuxConfig.directOwnEntries` of
    /// `sharedFolder`. Empty: none. Not together with `directWorkspace`. Run VMs only.
    public var directRoots: [URL]
    /// The write end of the console pipe, read into the guest log or the build log.
    public var consoleOutput: FileHandle
    /// Spec is silent: the console needs no input, since no getty runs on hvc0 (B15).
    public var consoleInput: FileHandle?
    /// The VM end of a `NetworkSocketPair` (MC-5).
    public var network: FileHandle
    /// Nil gives a new random locally administered address (spec 8.2 network row).
    public var macAddress: VZMACAddress?

    public init(
        role: LinuxVMRole,
        cpuCount: Int,
        memorySize: UInt64,
        rootDisk: URL,
        efiVariableStore: URL,
        seedDisk: URL? = nil,
        rosetta: Bool = false,
        sharedFolder: URL? = nil,
        directWorkspace: URL? = nil,
        directRoots: [URL] = [],
        consoleOutput: FileHandle,
        consoleInput: FileHandle? = nil,
        network: FileHandle,
        macAddress: VZMACAddress? = nil
    ) {
        self.role = role
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.rootDisk = rootDisk
        self.efiVariableStore = efiVariableStore
        self.seedDisk = seedDisk
        self.rosetta = rosetta
        self.sharedFolder = sharedFolder
        self.directWorkspace = directWorkspace
        self.directRoots = directRoots
        self.consoleOutput = consoleOutput
        self.consoleInput = consoleInput
        self.network = network
        self.macAddress = macAddress
    }
}

/// A configuration that passed the inspection and the framework's `validate()`.
public struct LinuxVMConfiguration {
    public let configuration: VZVirtualMachineConfiguration
    public let expectation: ConfigInspection.Expectation
    /// The new generic machine identifier, as the framework encodes it.
    public let machineIdentifier: Data
    /// The MAC address of the only network device, for the `av-netstack` arguments.
    public let macAddress: String
    /// The new EFI variable store.
    public let efiVariableStore: URL
    /// The B14 disk modes and the balloon, for the console log of the boot.
    public let summary: String
}

/// Builds the Linux guest configuration of spec 8.2 for run and build VMs, with B13, B14 and the
/// Rosetta share, then inspects the built object (`ConfigInspection`) and validates it.
///
/// Rosetta. MC-2 is read strictly (plan section 1, later rulings): only a run VM booted from an
/// image with `image.rosetta: true` gets the share. A build VM never does, even when its image
/// sets the key. Aviary never installs Rosetta (plan Q11).
public struct LinuxConfig: Sendable {
    /// The entries of a Direct mount share besides `workspace`, each a folder of the VM's own
    /// `vms/<vm-id>/share/` (spec 9.12; the guest's `/mnt/share/inbox`, `RunFileInbox`). A
    /// Direct mount run has no further folders, so `volumes` is not one of them.
    public static let directOwnEntries = ["inbox"]
    /// The entry of a Direct mount share that is the project root.
    public static let directWorkspaceEntry = "workspace"
    /// The entry of a Direct mount share of several folders for the root at `index` (from 0).
    public static func directRootEntry(_ index: Int) -> String { "root\(index)" }

    public typealias RosettaAvailability = @Sendable () -> VZLinuxRosettaAvailability
    public typealias Validator = @Sendable (VZVirtualMachineConfiguration) throws -> Void

    private let rosettaAvailability: RosettaAvailability
    private let validator: Validator

    /// - Parameters:
    ///   - rosettaAvailability: the framework's answer by default; tests inject one.
    ///   - validator: the framework's `validate()` by default.
    public init(
        rosettaAvailability: @escaping RosettaAvailability = {
            VZLinuxRosettaDirectoryShare.availability
        },
        validator: @escaping Validator = { try $0.validate() }
    ) {
        self.rosettaAvailability = rosettaAvailability
        self.validator = validator
    }

    /// Builds, inspects and validates the configuration. On any failure the new EFI variable
    /// store is removed again and nothing else is left behind.
    public func make(_ request: LinuxVMRequest) throws(AviaryError) -> LinuxVMConfiguration {
        try refuseShare(request)
        try checkSeed(request)
        let expectation = ConfigInspection.Expectation(
            role: request.role, rosetta: request.rosetta, shareFolder: request.sharedFolder,
            directWorkspace: request.directWorkspace, directRoots: request.directRoots)
        if expectation.wantsRosettaShare {
            try checkRosettaInstalled()
        }

        let store = try makeVariableStore(at: request.efiVariableStore)
        do throws(AviaryError) {
            let built = try assemble(request, store: store, expectation: expectation)
            try ConfigInspection.check(built.configuration, expecting: expectation)
            try validate(built.configuration)
            return built
        } catch {
            try? FileManager.default.removeItem(at: request.efiVariableStore)
            throw error
        }
    }

    private func validate(_ config: VZVirtualMachineConfiguration) throws(AviaryError) {
        do {
            try validator(config)
        } catch {
            throw AviaryError(
                .internal,
                message: "The VM configuration is not valid: \(error.localizedDescription)"
            )
        }
    }

    // MARK: Limits

    /// Spec 8.11: counts are clamped to the framework's limits.
    public static func clampedCPUCount(_ count: Int) -> Int {
        let low = VZVirtualMachineConfiguration.minimumAllowedCPUCount
        let high = VZVirtualMachineConfiguration.maximumAllowedCPUCount
        return min(max(count, low), high)
    }

    /// Spec 8.11: memory is clamped to the framework's limits.
    public static func clampedMemorySize(_ bytes: UInt64) -> UInt64 {
        // Spec is silent: the framework wants a whole number of MiB, so the size is rounded down
        // to one before the clamp.
        let mebibyte: UInt64 = 1024 * 1024
        let rounded = bytes / mebibyte * mebibyte
        let low = VZVirtualMachineConfiguration.minimumAllowedMemorySize
        let high = VZVirtualMachineConfiguration.maximumAllowedMemorySize
        return min(max(rounded, low), high)
    }

    // MARK: Refusals before anything is created

    private func refuseShare(_ request: LinuxVMRequest) throws(AviaryError) {
        if !request.directRoots.isEmpty {
            guard request.directWorkspace == nil, request.sharedFolder != nil,
                request.role == .run, request.directRoots.count <= ConfigureRun.maxDirectRoots
            else {
                throw AviaryError(
                    .shareRefused,
                    message: "Only a run VM with its own share folder gets a Direct mount of "
                        + "at most \(ConfigureRun.maxDirectRoots) folders, and not with a project root."
                )
            }
            for root in request.directRoots { try refuseNonFolder(root) }
            for name in Self.directOwnEntries {
                try refuseNonFolder(request.sharedFolder!.appendingPathComponent(name))
            }
        }
        if let direct = request.directWorkspace {
            guard request.sharedFolder != nil, request.role == .run else {
                throw AviaryError(
                    .shareRefused,
                    message: "Only a run VM with its own share folder gets a Direct mount.")
            }
            try refuseNonFolder(direct)
            for name in Self.directOwnEntries {
                try refuseNonFolder(request.sharedFolder!.appendingPathComponent(name))
            }
        }
        guard let folder = request.sharedFolder else { return }
        if !request.role.mayShare {
            throw AviaryError(
                .shareRefused,
                message: "A build VM never gets a shared folder (MC-2), so \(folder.path) "
                    + "was not shared."
            )
        }
        try refuseNonFolder(folder)
    }

    /// The share must be a real folder, not a link: the framework would follow a link.
    private func refuseNonFolder(_ folder: URL) throws(AviaryError) {
        var info = stat()
        guard lstat(folder.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw AviaryError(
                .shareRefused,
                message: "The share folder \(folder.path) is not a plain folder, so it was not "
                    + "shared."
            )
        }
    }

    private func checkSeed(_ request: LinuxVMRequest) throws(AviaryError) {
        switch (request.role, request.seedDisk) {
        case (.baseBuild, nil):
            throw AviaryError(.internal, message: "A base image build needs its seed disk.")
        case (.baseBuild, _?), (.run, nil), (.goldenBuild, nil), (.imageSession, nil):
            return
        case (.run, _?), (.goldenBuild, _?), (.imageSession, _?):
            throw AviaryError(
                .internal,
                message: "Only a base image build gets a seed disk (B13); this "
                    + "\(request.role.displayName) does not."
            )
        }
    }

    private func checkRosettaInstalled() throws(AviaryError) {
        switch rosettaAvailability() {
        case .installed:
            return
        case .notInstalled:
            // Spec is silent: the error code. The Mac is not ready for the request, so it is
            // `invalidState`.
            throw AviaryError(
                .invalidState,
                message: "Rosetta is not installed on this Mac. The image sets image.rosetta: "
                    + "true, so its VMs need it. Aviary does not install Rosetta. Install it with "
                    + "\"softwareupdate --install-rosetta\", then start again."
            )
        case .notSupported:
            throw AviaryError(
                .invalidState,
                message: "This Mac does not support Rosetta for Linux VMs. Remove "
                    + "image.rosetta: true from the image, or use a Mac with Apple silicon."
            )
        @unknown default:
            throw AviaryError(
                .invalidState,
                message: "Aviary cannot tell whether Rosetta is installed on this Mac, so it "
                    + "did not start a VM whose image sets image.rosetta: true."
            )
        }
    }

    // MARK: Building

    private func makeVariableStore(at url: URL) throws(AviaryError) -> VZEFIVariableStore {
        if FileManager.default.fileExists(atPath: url.path) {
            throw AviaryError(
                .internal,
                message: "Each VM gets a new EFI variable store, but \(url.path) already exists."
            )
        }
        do {
            return try VZEFIVariableStore(creatingVariableStoreAt: url, options: [])
        } catch {
            throw AviaryError(
                .internal,
                message: "Aviary could not create the EFI variable store at \(url.path): "
                    + "\(error.localizedDescription)"
            )
        }
    }

    private func assemble(
        _ request: LinuxVMRequest,
        store: VZEFIVariableStore,
        expectation: ConfigInspection.Expectation
    ) throws(AviaryError) -> LinuxVMConfiguration {
        let config = VZVirtualMachineConfiguration()

        let platform = VZGenericPlatformConfiguration()
        let identifier = VZGenericMachineIdentifier()
        platform.machineIdentifier = identifier
        config.platform = platform

        let loader = VZEFIBootLoader()
        loader.variableStore = store
        config.bootLoader = loader

        config.cpuCount = Self.clampedCPUCount(request.cpuCount)
        config.memorySize = Self.clampedMemorySize(request.memorySize)
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        config.storageDevices = try storageDevices(request)
        config.directorySharingDevices = try directorySharingDevices(expectation)

        let mac = request.macAddress ?? VZMACAddress.randomLocallyAdministered()
        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: request.network)
        network.macAddress = mac
        config.networkDevices = [network]

        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        let console = VZVirtioConsoleDeviceSerialPortConfiguration()
        console.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: request.consoleInput,
            fileHandleForWriting: request.consoleOutput
        )
        config.serialPorts = [console]

        return LinuxVMConfiguration(
            configuration: config,
            expectation: expectation,
            machineIdentifier: identifier.dataRepresentation,
            macAddress: mac.string,
            efiVariableStore: request.efiVariableStore,
            summary: ConfigInspection.summary(of: config)
        )
    }

    private func storageDevices(
        _ request: LinuxVMRequest
    ) throws(AviaryError) -> [VZStorageDeviceConfiguration] {
        // B14: caching cached and synchronization fsync, where spec 8.2 says automatic and none.
        let root = try diskAttachment(
            request.rootDisk,
            what: "root disk",
            readOnly: false,
            caching: .cached,
            synchronization: .fsync
        )
        var devices: [VZStorageDeviceConfiguration] = [
            VZVirtioBlockDeviceConfiguration(attachment: root)
        ]
        if request.role == .baseBuild, let seedURL = request.seedDisk {
            // Spec is silent: the seed's modes. It is read-only, so the framework's defaults
            // (automatic, full) are kept.
            let seed = try diskAttachment(
                seedURL,
                what: "seed disk",
                readOnly: true,
                caching: .automatic,
                synchronization: .full
            )
            devices.append(VZVirtioBlockDeviceConfiguration(attachment: seed))
        }
        return devices
    }

    private func diskAttachment(
        _ url: URL,
        what: String,
        readOnly: Bool,
        caching: VZDiskImageCachingMode,
        synchronization: VZDiskImageSynchronizationMode
    ) throws(AviaryError) -> VZDiskImageStorageDeviceAttachment {
        do {
            return try VZDiskImageStorageDeviceAttachment(
                url: url,
                readOnly: readOnly,
                cachingMode: caching,
                synchronizationMode: synchronization
            )
        } catch {
            throw AviaryError(
                .internal,
                message: "Aviary could not attach the \(what) \(url.path): "
                    + "\(error.localizedDescription)"
            )
        }
    }

    private func directorySharingDevices(
        _ expectation: ConfigInspection.Expectation
    ) throws(AviaryError) -> [VZDirectorySharingDeviceConfiguration] {
        var devices: [VZDirectorySharingDeviceConfiguration] = []
        if expectation.wantsWorkspaceShare, let folder = expectation.shareFolder {
            // Spec 8.2 share row: read-write, tag `share`, one folder. Spike 2 measured it.
            let device = VZVirtioFileSystemDeviceConfiguration(tag: ConfigInspection.shareTag)
            if let entries = expectation.directEntries {
                // Spec 9.12: the project itself is `workspace`; the guest's other folders stay
                // in the VM's own folder. All read-write.
                device.share = VZMultipleDirectoryShare(
                    directories: entries.mapValues { VZSharedDirectory(url: $0, readOnly: false) })
            } else {
                device.share = VZSingleDirectoryShare(
                    directory: VZSharedDirectory(url: folder, readOnly: false))
            }
            devices.append(device)
        }
        guard expectation.wantsRosettaShare else { return devices }
        let share: VZLinuxRosettaDirectoryShare
        do {
            share = try VZLinuxRosettaDirectoryShare()
        } catch {
            throw AviaryError(
                .invalidState,
                message: "Aviary could not use Rosetta on this Mac: \(error.localizedDescription)"
            )
        }
        let device = VZVirtioFileSystemDeviceConfiguration(tag: ConfigInspection.rosettaTag)
        device.share = share
        devices.append(device)
        return devices
    }
}
