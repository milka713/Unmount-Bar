import DiskArbitration
import Foundation
import IOKit

/// The kind of device a drive is.
public enum DriveKind: String, Sendable, Hashable {
    case usb, thunderbolt, sdCard, diskImage, network, other
}

/// A mounted volume: what Finder shows on the desktop.
public struct VolumeInfo: Sendable, Hashable, Identifiable {
    public var id: String { mountPath }
    /// The volume's BSD name (`disk4s1`); nil for a network share.
    public let bsdName: String?
    public let name: String
    public let mountPath: String
    /// Localised format name, such as "Mac OS Extended (Journaled)".
    public let format: String?
    public let totalBytes: Int64?
    public let availableBytes: Int64?
    public let isReadOnly: Bool

    public init(bsdName: String?, name: String, mountPath: String, format: String?,
                totalBytes: Int64?, availableBytes: Int64?, isReadOnly: Bool) {
        self.bsdName = bsdName
        self.name = name
        self.mountPath = mountPath
        self.format = format
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.isReadOnly = isReadOnly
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
        .volumeLocalizedFormatDescriptionKey, .volumeIsBrowsableKey,
    ]

    /// The external drives: mounted volumes that are not on an internal
    /// disk, grouped by the physical disk they live on. Disk images and
    /// network shares count as external.
    public static func snapshot(session: DASession) -> [Drive] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                         options: [.skipHiddenVolumes]) ?? []
        var drives: [String: Drive] = [:]
        var order: [String] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsRootFileSystem != true,
                  values.volumeIsBrowsable != false else { continue }
            let path = url.path
            let name = values.volumeLocalizedName ?? values.volumeName ?? url.lastPathComponent
            let total = values.volumeTotalCapacity.map(Int64.init)
            let available = values.volumeAvailableCapacity.map(Int64.init)
            let format = values.volumeLocalizedFormatDescription
            let readOnly = values.volumeIsReadOnly ?? false

            if values.volumeIsLocal == false {
                let volume = VolumeInfo(bsdName: nil, name: name, mountPath: path, format: format,
                                        totalBytes: total, availableBytes: available, isReadOnly: readOnly)
                drives[path] = Drive(id: path, model: nil, kind: .network, isEjectable: false, volumes: [volume])
                order.append(path)
                continue
            }

            guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
                  let desc = DADiskCopyDescription(disk) as? [String: Any] else { continue }
            let model = deviceModel(desc)
            let isImage = isDiskImage(desc)
            let isInternal = desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool ?? false
            if isInternal && !isImage { continue }

            let bsd = DADiskGetBSDName(disk).map { String(cString: $0) }
            let physical = PhysicalDisk.wholeBSDName(for: disk) ?? bsd ?? path
            let volume = VolumeInfo(bsdName: bsd, name: name, mountPath: path, format: format,
                                    totalBytes: total, availableBytes: available, isReadOnly: readOnly)
            if drives[physical] == nil {
                let kind = isImage ? .diskImage : kind(protocol: desc[kDADiskDescriptionDeviceProtocolKey as String] as? String)
                drives[physical] = Drive(id: physical, model: isImage ? nil : model, kind: kind,
                                         isEjectable: PhysicalDisk.isEjectable(physical, session: session)
                                            ?? (desc[kDADiskDescriptionMediaEjectableKey as String] as? Bool ?? true),
                                         volumes: [])
                order.append(physical)
            }
            drives[physical]?.volumes.append(volume)
        }
        return order.compactMap { drives[$0] }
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

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
