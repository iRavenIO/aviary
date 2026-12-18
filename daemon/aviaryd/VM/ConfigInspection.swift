import AviaryKit
import Foundation
import Virtualization

/// One way in which a built configuration breaks spec 8.2, MC-2, MC-5 or amendment B14.
public struct ConfigViolation: Sendable, Equatable, Hashable, CustomStringConvertible {
    /// The rule a violation breaks.
    public enum Rule: String, Sendable, CaseIterable, Hashable {
        /// MC-2: build VMs have no file system device; a run VM has only the Rosetta share and
        /// the workspace share.
        case share
        /// MC-5: exactly one network device, on a file-handle attachment.
        case network
        /// Spec 8.2: a random locally administered unicast MAC address.
        case macAddress
        /// Spec 8.2: no graphics, keyboard, pointer, audio, USB, clipboard or other device.
        case forbiddenDevice
        /// Spec 8.2: entropy, balloon, socket and console devices, one of each.
        case requiredDevice
        /// Spec 8.2 and B14: the root disk, and the read-only seed of base builds (B13).
        case storage
        /// Spec 8.2: the generic platform with a machine identifier and no nested virtualization.
        case platform
        /// Spec 8.2: the EFI boot loader with its own variable store.
        case bootLoader
        /// Spec 8.11: CPU count and memory size within the framework's limits.
        case resources
    }

    public let rule: Rule
    public let detail: String

    public init(_ rule: Rule, _ detail: String) {
        self.rule = rule
        self.detail = detail
    }

    public var description: String { "\(rule.rawValue): \(detail)" }
}

/// Checks on the built `VZVirtualMachineConfiguration` object, not on its inputs (spec 8.2 end,
/// L3234-3236). Any violation refuses the start.
///
/// The checks name the allowed classes only. A forbidden class is reported by its runtime name,
/// so this code holds no reference to the NAT or bridged attachment (task 21 checks the binary).
public enum ConfigInspection {
    /// The tag of the Rosetta share (spec 8.2 optional row).
    public static let rosettaTag = "rosetta"
    /// The tag of the workspace share of a run VM (M2 plan task 6, spec 8.2 share row).
    public static let shareTag = "share"

    /// What the configuration must look like.
    public struct Expectation: Sendable, Equatable {
        public var role: LinuxVMRole
        /// `image.rosetta` of the image the VM boots from. A build VM never gets the share.
        public var rosetta: Bool
        /// The folder the run VM's `share` device must expose. Nil: no workspace share. A build
        /// VM never has one, whatever is set here.
        public var shareFolder: URL?
        /// Direct mount (spec 9.12): the project root that must be the `workspace` entry of a
        /// `VZMultipleDirectoryShare`. Nil: the share is the one folder `shareFolder`.
        public var directWorkspace: URL?
        /// Direct mount of several folders (desktop SSH plan, D5a): the roots that must be the
        /// entries `root0`, `root1`, ... of a `VZMultipleDirectoryShare`. Empty: none.
        public var directRoots: [URL]

        public init(
            role: LinuxVMRole, rosetta: Bool, shareFolder: URL? = nil, directWorkspace: URL? = nil,
            directRoots: [URL] = []
        ) {
            self.directRoots = directRoots
            self.role = role
            self.rosetta = rosetta
            self.shareFolder = shareFolder
            self.directWorkspace = directWorkspace
        }

        /// The exact entries of a Direct mount share: `workspace`, the project root, and each
        /// of `LinuxConfig.directOwnEntries` in `shareFolder`. Nil for any other VM.
        public var directEntries: [String: URL]? {
            guard let folder = shareFolder, role == .run else { return nil }
            var entries: [String: URL]
            if !directRoots.isEmpty {
                // A project root and several folders together are not a layout: the strict
                // check then expects the project entry alone and so refuses the roots.
                guard directWorkspace == nil else { return nil }
                entries = [:]
                for (index, root) in directRoots.enumerated() {
                    entries[LinuxConfig.directRootEntry(index)] = root
                }
            } else if let direct = directWorkspace {
                entries = [LinuxConfig.directWorkspaceEntry: direct]
            } else {
                return nil
            }
            for name in LinuxConfig.directOwnEntries {
                entries[name] = folder.appendingPathComponent(name, isDirectory: true)
            }
            return entries
        }

        /// True when the VM must have the `share` device over `shareFolder`.
        public var wantsWorkspaceShare: Bool { shareFolder != nil && role.mayShare }

        /// True when the VM must have exactly one file system device: the Rosetta share.
        public var wantsRosettaShare: Bool { rosetta && !role.isBuild }
    }

    /// Every violation found, in a fixed order. Empty means the configuration may start.
    public static func violations(
        of config: VZVirtualMachineConfiguration,
        expecting expectation: Expectation
    ) -> [ConfigViolation] {
        var found: [ConfigViolation] = []
        found += platformViolations(config)
        found += bootLoaderViolations(config)
        found += resourceViolations(config)
        found += storageViolations(config, expectation)
        found += shareViolations(config, expectation)
        found += networkViolations(config)
        found += requiredDeviceViolations(config)
        found += forbiddenDeviceViolations(config)
        return found
    }

    /// Throws when any violation is found. The message lists each one.
    public static func check(
        _ config: VZVirtualMachineConfiguration,
        expecting expectation: Expectation
    ) throws(AviaryError) {
        let found = violations(of: config, expecting: expectation)
        guard !found.isEmpty else { return }
        // Spec is silent: the error code for a configuration Aviary built wrongly. It is a fault
        // in Aviary, not in the user's input, so it is `internal`.
        let lines = found.map { "- \($0.description)" }.joined(separator: "\n")
        throw AviaryError(
            .internal,
            message: "Aviary refused to start the \(expectation.role.displayName) because its "
                + "configuration breaks the VM rules:\n\(lines)"
        )
    }

    /// One line with the B14 disk modes and the balloon, for the console log of every boot
    /// (plan section 3).
    public static func summary(of config: VZVirtualMachineConfiguration) -> String {
        var parts: [String] = []
        if let root = config.storageDevices.first?.attachment as? VZDiskImageStorageDeviceAttachment
        {
            parts.append("root disk caching=\(name(root.cachingMode))")
            parts.append("synchronization=\(name(root.synchronizationMode))")
        } else {
            parts.append("root disk missing")
        }
        parts.append("balloon=\(config.memoryBalloonDevices.count)")
        parts.append("cpus=\(config.cpuCount)")
        parts.append("memory=\(config.memorySize / (1024 * 1024))MiB")
        parts.append("fileSystemDevices=\(config.directorySharingDevices.count)")
        return parts.joined(separator: " ")
    }

    // MARK: Checks

    private static func platformViolations(
        _ config: VZVirtualMachineConfiguration
    ) -> [ConfigViolation] {
        guard let platform = config.platform as? VZGenericPlatformConfiguration else {
            return [.init(.platform, "the platform is \(typeName(config.platform)), not generic")]
        }
        var found: [ConfigViolation] = []
        if platform.machineIdentifier.dataRepresentation.isEmpty {
            found.append(.init(.platform, "the machine identifier is empty"))
        }
        if platform.isNestedVirtualizationEnabled {
            found.append(.init(.platform, "nested virtualization is on"))
        }
        return found
    }

    private static func bootLoaderViolations(
        _ config: VZVirtualMachineConfiguration
    ) -> [ConfigViolation] {
        guard let loader = config.bootLoader as? VZEFIBootLoader else {
            let name = config.bootLoader.map(typeName) ?? "missing"
            return [.init(.bootLoader, "the boot loader is \(name), not EFI")]
        }
        guard loader.variableStore != nil else {
            return [.init(.bootLoader, "the EFI boot loader has no variable store")]
        }
        return []
    }

    private static func resourceViolations(
        _ config: VZVirtualMachineConfiguration
    ) -> [ConfigViolation] {
        var found: [ConfigViolation] = []
        let cpuRange =
            VZVirtualMachineConfiguration
            .minimumAllowedCPUCount...VZVirtualMachineConfiguration.maximumAllowedCPUCount
        if !cpuRange.contains(config.cpuCount) {
            found.append(.init(.resources, "\(config.cpuCount) CPUs is outside \(cpuRange)"))
        }
        let memoryRange =
            VZVirtualMachineConfiguration
            .minimumAllowedMemorySize...VZVirtualMachineConfiguration.maximumAllowedMemorySize
        if !memoryRange.contains(config.memorySize) {
            found.append(
                .init(.resources, "\(config.memorySize) bytes of memory is outside \(memoryRange)")
            )
        }
        return found
    }

    private static func storageViolations(
        _ config: VZVirtualMachineConfiguration,
        _ expectation: Expectation
    ) -> [ConfigViolation] {
        let devices = config.storageDevices
        let wanted = expectation.role == .baseBuild ? 2 : 1
        var found: [ConfigViolation] = []
        if devices.count != wanted {
            let what = wanted == 2 ? "a root disk and a seed disk" : "a root disk only"
            found.append(
                .init(.storage, "\(devices.count) storage devices where the role wants \(what)")
            )
        }
        for (index, device) in devices.enumerated() {
            let label = index == 0 ? "root disk" : (index == 1 ? "seed disk" : "storage device")
            guard device is VZVirtioBlockDeviceConfiguration else {
                found.append(.init(.storage, "the \(label) is \(typeName(device)), not virtio"))
                continue
            }
            guard let disk = device.attachment as? VZDiskImageStorageDeviceAttachment else {
                let name = typeName(device.attachment)
                found.append(
                    .init(.storage, "the \(label) uses \(name), not a disk image attachment")
                )
                continue
            }
            if index == 0 {
                if disk.isReadOnly {
                    found.append(.init(.storage, "the root disk is read-only"))
                }
                if disk.cachingMode != .cached {
                    let mode = name(disk.cachingMode)
                    found.append(.init(.storage, "the root disk caching is \(mode), not cached"))
                }
                if disk.synchronizationMode != .fsync {
                    let mode = name(disk.synchronizationMode)
                    found.append(
                        .init(.storage, "the root disk synchronization is \(mode), not fsync")
                    )
                }
            } else if !disk.isReadOnly {
                found.append(.init(.storage, "the \(label) is writable"))
            }
        }
        return found
    }

    private static func shareViolations(
        _ config: VZVirtualMachineConfiguration,
        _ expectation: Expectation
    ) -> [ConfigViolation] {
        let devices = config.directorySharingDevices
        var found: [ConfigViolation] = []
        if !expectation.role.mayShare {
            // MC-2: a build VM from a script has no file system device, whatever else was
            // asked for. An image session VM may have the workspace share, never Rosetta.
            if !devices.isEmpty {
                found.append(
                    .init(
                        .share, "a build VM has \(devices.count) file system devices; it has none")
                )
            }
            return found
        }
        let wanted =
            (expectation.wantsRosettaShare ? 1 : 0) + (expectation.wantsWorkspaceShare ? 1 : 0)
        if devices.count != wanted {
            found.append(
                .init(
                    .share,
                    "\(devices.count) file system devices where the VM has \(wanted) "
                        + "(the Rosetta share and the workspace share, as the request names them)"
                )
            )
        }
        var seen: Set<String> = []
        for device in devices {
            found += shareShapeViolations(device, expectation, seen: &seen)
        }
        return found
    }

    /// Direct mount (spec 9.12): one `VZMultipleDirectoryShare` with exactly `entries`, each
    /// read-write. A missing, extra or moved entry is a violation, so nothing else of the Mac
    /// is reachable.
    private static func directShareViolations(
        _ share: VZDirectoryShare, _ entries: [String: URL]
    ) -> [ConfigViolation] {
        guard let multiple = share as? VZMultipleDirectoryShare else {
            return [
                .init(.share, "the share device shares \(typeName(share)), not the Direct mount")
            ]
        }
        var found: [ConfigViolation] = []
        let names = Set(multiple.directories.keys)
        if names != Set(entries.keys) {
            found.append(
                .init(
                    .share,
                    "the share device has entries \(names.sorted()), not \(entries.keys.sorted())"))
        }
        for (name, directory) in multiple.directories.sorted(by: { $0.key < $1.key }) {
            if directory.isReadOnly {
                found.append(.init(.share, "the share entry \(name) is read-only"))
            }
            if let want = entries[name], canonical(directory.url) != canonical(want) {
                found.append(
                    .init(
                        .share,
                        "the share entry \(name) shares \(directory.url.path), not \(want.path)"))
            }
        }
        return found
    }

    /// A file system device is allowed only as the virtio device with tag `rosetta` over the
    /// framework's Rosetta share, or with tag `share` over one `VZSingleDirectoryShare` of the
    /// folder the request named, read-write. Anything else could expose host files (MC-2).
    private static func shareShapeViolations(
        _ device: VZDirectorySharingDeviceConfiguration,
        _ expectation: Expectation,
        seen: inout Set<String>
    ) -> [ConfigViolation] {
        guard let virtio = device as? VZVirtioFileSystemDeviceConfiguration else {
            return [.init(.share, "a file system device is \(typeName(device)), not virtio")]
        }
        var found: [ConfigViolation] = []
        if !seen.insert(virtio.tag).inserted {
            found.append(.init(.share, "two file system devices have tag \(virtio.tag)"))
        }
        switch virtio.tag {
        case rosettaTag:
            if !expectation.wantsRosettaShare {
                found.append(.init(.share, "a rosetta share on a VM that does not get it"))
            }
            if let share = virtio.share {
                if !(share is VZLinuxRosettaDirectoryShare) {
                    found.append(
                        .init(.share, "the rosetta device shares \(typeName(share)), not Rosetta")
                    )
                }
            } else {
                found.append(.init(.share, "the rosetta device has no share"))
            }
        case shareTag:
            guard expectation.wantsWorkspaceShare, let folder = expectation.shareFolder else {
                found.append(.init(.share, "a share device on a VM that does not get one"))
                break
            }
            guard let share = virtio.share else {
                found.append(.init(.share, "the share device has no share"))
                break
            }
            if let entries = expectation.directEntries {
                found += directShareViolations(share, entries)
                break
            }
            guard let single = share as? VZSingleDirectoryShare else {
                found.append(
                    .init(.share, "the share device shares \(typeName(share)), not one folder")
                )
                break
            }
            if single.directory.isReadOnly {
                found.append(.init(.share, "the share device is read-only; it must be read-write"))
            }
            if canonical(single.directory.url) != canonical(folder) {
                found.append(
                    .init(
                        .share,
                        "the share device shares \(single.directory.url.path), not \(folder.path)"
                    )
                )
            }
        default:
            found.append(
                .init(
                    .share,
                    "a file system device has tag \(virtio.tag), not \(rosettaTag) or \(shareTag)"
                )
            )
        }
        return found
    }

    private static func canonical(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func networkViolations(
        _ config: VZVirtualMachineConfiguration
    ) -> [ConfigViolation] {
        let devices = config.networkDevices
        var found: [ConfigViolation] = []
        if devices.count != 1 {
            found.append(.init(.network, "\(devices.count) network devices; exactly one belongs"))
        }
        for device in devices {
            guard device is VZVirtioNetworkDeviceConfiguration else {
                found.append(.init(.network, "a network device is \(typeName(device))"))
                continue
            }
            if let attachment = device.attachment {
                if !(attachment is VZFileHandleNetworkDeviceAttachment) {
                    found.append(
                        .init(
                            .network,
                            "a network device uses \(typeName(attachment)), not a file handle"
                        )
                    )
                }
            } else {
                found.append(.init(.network, "a network device has no attachment"))
            }
            let mac = device.macAddress
            if !mac.isLocallyAdministeredAddress {
                found.append(.init(.macAddress, "\(mac.string) is not locally administered"))
            }
            if !mac.isUnicastAddress {
                found.append(.init(.macAddress, "\(mac.string) is not a unicast address"))
            }
        }
        return found
    }

    private static func requiredDeviceViolations(
        _ config: VZVirtualMachineConfiguration
    ) -> [ConfigViolation] {
        var found: [ConfigViolation] = []
        if config.entropyDevices.count != 1
            || !(config.entropyDevices.first is VZVirtioEntropyDeviceConfiguration)
        {
            found.append(.init(.requiredDevice, "the VM needs exactly one virtio entropy device"))
        }
        if config.memoryBalloonDevices.count != 1
            || !(config.memoryBalloonDevices.first
                is VZVirtioTraditionalMemoryBalloonDeviceConfiguration)
        {
            found.append(.init(.requiredDevice, "the VM needs exactly one memory balloon"))
        }
        if config.socketDevices.count != 1
            || !(config.socketDevices.first is VZVirtioSocketDeviceConfiguration)
        {
            found.append(.init(.requiredDevice, "the VM needs exactly one virtio socket device"))
        }
        let console = config.serialPorts.first as? VZVirtioConsoleDeviceSerialPortConfiguration
        if config.serialPorts.count != 1 || console == nil {
            found.append(.init(.requiredDevice, "the VM needs exactly one virtio console port"))
        } else if !(console?.attachment is VZFileHandleSerialPortAttachment) {
            let name = console?.attachment.map(typeName) ?? "nothing"
            found.append(.init(.requiredDevice, "the console port uses \(name), not a file handle"))
        }
        return found
    }

    private static func forbiddenDeviceViolations(
        _ config: VZVirtualMachineConfiguration
    ) -> [ConfigViolation] {
        var found: [ConfigViolation] = []
        func refuse(_ count: Int, _ what: String) {
            if count > 0 { found.append(.init(.forbiddenDevice, "\(count) \(what)")) }
        }
        refuse(config.graphicsDevices.count, "graphics devices")
        refuse(config.keyboards.count, "keyboards")
        refuse(config.pointingDevices.count, "pointing devices")
        refuse(config.audioDevices.count, "audio devices")
        refuse(config.usbControllers.count, "USB controllers")
        // Console devices carry clipboard sharing (the Spice agent port). The guest console is
        // the serial port above.
        refuse(config.consoleDevices.count, "console devices")
        if #available(macOS 27.0, *) {
            refuse(config.customVirtioDevices.count, "custom virtio devices")
        }
        return found
    }

    // MARK: Names

    private static func typeName(_ value: Any) -> String {
        String(describing: type(of: value))
    }

    static func name(_ mode: VZDiskImageCachingMode) -> String {
        switch mode {
        case .automatic: return "automatic"
        case .cached: return "cached"
        case .uncached: return "uncached"
        @unknown default: return "unknown(\(mode.rawValue))"
        }
    }

    static func name(_ mode: VZDiskImageSynchronizationMode) -> String {
        switch mode {
        case .full: return "full"
        case .fsync: return "fsync"
        case .none: return "none"
        @unknown default: return "unknown(\(mode.rawValue))"
        }
    }
}
