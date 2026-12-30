import DiskArbitration
import Foundation
import IOKit

/// The kind of device a drive is.
public enum DriveKind: String, Sendable, Hashable {
    case usb, thunderbolt, sdCard, diskImage, network, other
}

/// A volume of a drive: mounted, as Finder shows it on the desktop, or
/// unmounted, with the drive still connected.
public struct VolumeInfo: Sendable, Hashable, Identifiable {
    public var id: String { bsdName ?? mountPath ?? name }
    /// The volume's BSD name (`disk4s1`); nil for a network share.
    public let bsdName: String?
    public let name: String
    /// Where it is mounted; nil while it is not.
    public let mountPath: String?
    /// Localised format name, such as "Mac OS Extended (Journaled)".
    public let format: String?
    public let totalBytes: Int64?
    public let availableBytes: Int64?
    public let isReadOnly: Bool
    /// An encrypted volume asks for its password to be mounted again.
    public let isEncrypted: Bool

    public var isMounted: Bool { mountPath != nil }

    func with(bsdName: String?, isEncrypted: Bool) -> VolumeInfo {
        VolumeInfo(bsdName: bsdName, name: name, mountPath: mountPath, format: format, totalBytes: totalBytes,
                   availableBytes: availableBytes, isReadOnly: isReadOnly, isEncrypted: isEncrypted)
    }

    public init(bsdName: String?, name: String, mountPath: String?, format: String?,
                totalBytes: Int64?, availableBytes: Int64?, isReadOnly: Bool, isEncrypted: Bool = false) {
        self.bsdName = bsdName
        self.name = name
        self.mountPath = mountPath
        self.format = format
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.isReadOnly = isReadOnly
        self.isEncrypted = isEncrypted
    }
}

/// One thing to unplug: a physical disk (or disk image, or network share)
/// and the volumes mounted from it.
public struct Drive: Sendable, Hashable, Identifiable {
    /// The BSD name of the physical whole disk (`disk4`). For a network
    /// share, its mount path.
    public let id: String
    /// Vendor and model as the device reports them, such as "WD Elements 25A2".
    public let model: String?
    public let kind: DriveKind
    /// Whether the device can be ejected after it is unmounted. A network
    /// share is only unmounted.
    public let isEjectable: Bool
    public var volumes: [VolumeInfo]

    public init(id: String, model: String?, kind: DriveKind, isEjectable: Bool, volumes: [VolumeInfo]) {
        self.id = id
        self.model = model
        self.kind = kind
        self.isEjectable = isEjectable
        self.volumes = volumes
    }

    /// Where its mounted volumes are.
    public var mountPaths: [String] { volumes.compactMap(\.mountPath) }

    /// Some volume is mounted.
    public var isMounted: Bool { volumes.contains(where: \.isMounted) }

    public var unmountedVolumes: [VolumeInfo] { volumes.filter { !$0.isMounted } }

    /// The volume names together, as Finder names them.
    public var displayName: String {
        volumes.map(\.name).joined(separator: ", ")
    }

    public var totalBytes: Int64? {
        let all = volumes.compactMap(\.totalBytes)
        return all.isEmpty ? nil : all.reduce(0, +)
    }

    public var availableBytes: Int64? {
        let all = volumes.compactMap(\.availableBytes)
        return all.isEmpty ? nil : all.reduce(0, +)
    }
}

/// Reads which external drives are connected now.
public enum DriveCatalog {
    static let keys: [URLResourceKey] = [
        .volumeNameKey, .volumeLocalizedNameKey, .volumeIsRootFileSystemKey, .volumeIsLocalKey,
        .volumeIsReadOnlyKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        .volumeLocalizedFormatDescriptionKey, .volumeIsBrowsableKey, .volumeURLKey,
    ]

    /// The external drives: volumes that are not on an internal disk,
    /// grouped by the physical disk they live on. Disk images and network
    /// shares count as external. Volumes of a connected disk that are not
    /// mounted are listed too, so they can be mounted again. Safe off the
    /// main thread, with a session that is not scheduled on a queue.
    public static func snapshot(session: DASession) -> [Drive] {
        var drives: [String: Drive] = [:]
        var order: [String] = []

        func add(_ volume: VolumeInfo, disk: DADisk, desc: [String: Any]) {
            let isImage = isDiskImage(desc)
            let physical = PhysicalDisk.wholeBSDName(for: disk) ?? volume.bsdName ?? volume.id
            if drives[physical] == nil {
                let kind = isImage ? .diskImage : kind(protocol: desc[kDADiskDescriptionDeviceProtocolKey as String] as? String)
                drives[physical] = Drive(id: physical, model: isImage ? nil : deviceModel(desc), kind: kind,
                                         isEjectable: PhysicalDisk.isEjectable(physical, session: session)
                                            ?? (desc[kDADiskDescriptionMediaEjectableKey as String] as? Bool ?? true),
                                         volumes: [])
                order.append(physical)
            }
            drives[physical]?.volumes.append(volume)
        }

        // What the mount table shows now; then every leaf medium, for the
        // volumes it does not list: those not mounted, and those mounted a
        // moment ago, which DiskArbitration knows before the list catches up.
        var seen: Set<String> = []
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        for url in urls {
            guard let mounted = mountedVolume(at: url) else { continue }
            if mounted.isNetwork {
                let path = url.path
                drives[path] = Drive(id: path, model: nil, kind: .network, isEjectable: false, volumes: [mounted.volume])
                order.append(path)
                continue
            }
            guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
                  let desc = DADiskCopyDescription(disk) as? [String: Any], isExternal(desc) else { continue }
            let bsd = DADiskGetBSDName(disk).map { String(cString: $0) }
            if let bsd { seen.insert(bsd) }
            add(mounted.volume.with(bsdName: bsd, isEncrypted: isEncrypted(desc)), disk: disk, desc: desc)
        }

        for bsd in PhysicalDisk.leafMedia() where !seen.contains(bsd) {
            guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd),
                  let desc = DADiskCopyDescription(disk) as? [String: Any], isExternal(desc) else { continue }
            if let url = desc[kDADiskDescriptionVolumePathKey as String] as? URL {
                guard let mounted = mountedVolume(at: url), !mounted.isNetwork else { continue }
                add(mounted.volume.with(bsdName: bsd, isEncrypted: isEncrypted(desc)), disk: disk, desc: desc)
                continue
            }
            guard isUnmountedUserVolume(desc, disk: disk) else { continue }
            let name = desc[kDADiskDescriptionVolumeNameKey as String] as? String
                ?? String(localized: "Untitled", bundle: .app)
            add(VolumeInfo(bsdName: bsd, name: name, mountPath: nil,
                           format: desc[kDADiskDescriptionVolumeTypeKey as String] as? String,
                           totalBytes: (desc[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.int64Value,
                           availableBytes: nil,
                           isReadOnly: !(desc[kDADiskDescriptionMediaWritableKey as String] as? Bool ?? true),
                           isEncrypted: isEncrypted(desc)),
                disk: disk, desc: desc)
        }

        // Volumes in disk order (disk4s1, disk4s2, ..., disk4s10).
        return order.compactMap { id in
            drives[id].map { drive in
                var d = drive
                d.volumes.sort { $0.id.compare($1.id, options: .numeric) == .orderedAscending }
                return d
            }
        }
    }

    /// A volume mounted at the URL as the user sees it; nil for the startup
    /// disk, a volume hidden from Finder, or a path that is no mount point.
    static func mountedVolume(at url: URL) -> (volume: VolumeInfo, isNetwork: Bool)? {
        guard let values = try? url.resourceValues(forKeys: Set(keys)),
              values.volumeIsRootFileSystem != true,
              values.volumeIsBrowsable != false,
              values.volume?.standardizedFileURL.path == url.standardizedFileURL.path else { return nil }
        let volume = VolumeInfo(bsdName: nil, name: values.volumeLocalizedName ?? values.volumeName ?? url.lastPathComponent,
                                mountPath: url.path, format: values.volumeLocalizedFormatDescription,
                                totalBytes: values.volumeTotalCapacity.map(Int64.init),
                                availableBytes: values.volumeAvailableCapacity.map(Int64.init),
                                isReadOnly: values.volumeIsReadOnly ?? false)
        return (volume, values.volumeIsLocal == false)
    }

    /// Not on an internal disk, or a disk image (which reports itself as one).
    static func isExternal(_ desc: [String: Any]) -> Bool {
        isDiskImage(desc) || !(desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool ?? false)
    }

    static func isEncrypted(_ desc: [String: Any]) -> Bool {
        desc[kDADiskDescriptionMediaEncryptedKey as String] as? Bool ?? false
    }

    /// The partitions macOS keeps to itself, never mounted for the user.
    static let hiddenContent: Set<String> = [
        "C12A7328-F81F-11D2-BA4B-00A0C93EC93B", // EFI system partition
        "426F6F74-0000-11AA-AA11-00306543ECAC", // Apple_Boot (recovery)
    ]

    /// A volume with a file system the user could mount, not mounted now,
    /// and no system role (Preboot, Recovery, VM... of a startup disk).
    static func isUnmountedUserVolume(_ desc: [String: Any], disk: DADisk) -> Bool {
        guard desc[kDADiskDescriptionVolumeMountableKey as String] as? Bool == true,
              desc[kDADiskDescriptionVolumePathKey as String] == nil else { return false }
        if let content = desc[kDADiskDescriptionMediaContentKey as String] as? String,
           hiddenContent.contains(content.uppercased()) { return false }
        return PhysicalDisk.apfsRole(of: disk) == 0
    }

    static func isDiskImage(_ desc: [String: Any]) -> Bool {
        let model = desc[kDADiskDescriptionDeviceModelKey as String] as? String ?? ""
        let proto = desc[kDADiskDescriptionDeviceProtocolKey as String] as? String ?? ""
        return model.trimmingCharacters(in: .whitespaces) == "Disk Image" || proto == "Virtual Interface"
    }

    static func deviceModel(_ desc: [String: Any]) -> String? {
        let vendor = (desc[kDADiskDescriptionDeviceVendorKey as String] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let model = (desc[kDADiskDescriptionDeviceModelKey as String] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let both = [vendor, model].filter { !$0.isEmpty }.joined(separator: " ")
        return both.isEmpty ? nil : both
    }

    public static func kind(protocol proto: String?) -> DriveKind {
        let p = (proto ?? "").lowercased()
        if p.contains("usb") { return .usb }
        if p.contains("thunderbolt") { return .thunderbolt }
        if p.contains("secure digital") || p == "sd" { return .sdCard }
        if p.contains("virtual") { return .diskImage }
        return .other
    }
}

/// Finds the physical disk behind a volume.
///
/// An APFS volume sits on a synthesized container disk (`disk5`) built on a
/// partition (`disk4s2`) of the physical disk (`disk4`). Ejecting the
/// container reports success but leaves the physical disk attached, so the
/// eject must go to the physical whole disk: the outermost whole IOMedia
/// above the volume.
public enum PhysicalDisk {
    public static func wholeBSDName(for disk: DADisk) -> String? {
        guard let whole = DADiskCopyWholeDisk(disk) else { return nil }
        var result = DADiskGetBSDName(whole).map { String(cString: $0) }
        let media = DADiskCopyIOMedia(whole)
        guard media != 0 else { return result }
        defer { IOObjectRelease(media) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(media, kIOServicePlane,
                                            IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively),
                                            &iterator) == KERN_SUCCESS else { return result }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard IOObjectConformsTo(entry, "IOMedia") != 0,
                  (property(entry, "Whole") as? Bool) == true,
                  let bsd = property(entry, "BSD Name") as? String else { continue }
            result = bsd
        }
        return result
    }

    public static func isEjectable(_ bsdName: String, session: DASession) -> Bool? {
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
              let desc = DADiskCopyDescription(disk) as? [String: Any] else { return nil }
        return desc[kDADiskDescriptionMediaEjectableKey as String] as? Bool
    }

    /// The BSD names of every leaf medium: the volumes and partitions the
    /// system knows, mounted or not.
    public static func leafMedia() -> [String] {
        guard let matching = IOServiceMatching("IOMedia") as NSMutableDictionary? else { return [] }
        matching["Leaf"] = true
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var names: [String] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            if let bsd = property(entry, "BSD Name") as? String { names.append(bsd) }
        }
        return names
    }

    /// An APFS volume's role: 0 for a user's volume; nil if not APFS.
    static func apfsRole(of disk: DADisk) -> Int? {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        return (property(media, "RoleValue") as? NSNumber)?.intValue ?? 0
    }

    /// An encrypted APFS volume that is locked: the system marks it so in
    /// the I/O Registry. False for every other volume.
    public static func isLocked(_ disk: DADisk) -> Bool {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return false }
        defer { IOObjectRelease(media) }
        return property(media, "Locked") as? Bool == true
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
