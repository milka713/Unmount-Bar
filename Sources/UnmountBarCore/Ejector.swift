import DiskArbitration
import Foundation

/// The outcome of an unmount or eject.
public enum EjectResult: Sendable, Equatable {
    case ejected
    /// A process holds the disk. `dissenter` is the one DiskArbitration
    /// named, when it named one.
    case busy(dissenter: pid_t?)
    /// It failed for another reason (the disk went away, no permission...).
    case failed(status: Int32, message: String?)
}

/// What to do with a drive.
public enum DriveAction: Sendable, Equatable {
    /// Unmount every volume, then eject the device: it can be unplugged.
    case eject
    /// Unmount every volume and leave the device connected, to be mounted
    /// again without unplugging it.
    case unmount
}

/// Unmounts every volume of a drive, then ejects the physical disk, through
/// DiskArbitration as Finder does.
@MainActor
public final class Ejector {
    private let session: DASession

    /// Its own DiskArbitration session, served on the main queue, where the
    /// unmount and eject callbacks arrive.
    public init() {
        session = DASessionCreate(kCFAllocatorDefault)!
        DASessionSetDispatchQueue(session, .main)
    }

    /// `force` unmounts even with files open: the last resort, which can
    /// lose what a program had not yet written.
    ///
    /// A normal unmount goes through FileManager, which names the process
    /// that dissented. A forced one goes through DiskArbitration, the only
    /// public interface with a force option. Then the physical disk is
    /// ejected: for APFS that is the disk under the synthesized container,
    /// which ejecting the container alone would leave attached.
    public func eject(_ drive: Drive, force: Bool = false) async -> EjectResult {
        await perform(.eject, on: drive, force: force)
    }

    /// Every volume unmounted, the device left connected.
    public func unmount(_ drive: Drive, force: Bool = false) async -> EjectResult {
        await perform(.unmount, on: drive, force: force)
    }

    public func perform(_ action: DriveAction, on drive: Drive, force: Bool = false) async -> EjectResult {
        for path in drive.mountPaths {
            let url = URL(fileURLWithPath: path)
            let result = force ? await forceUnmount(url) : await unmount(url)
            if result != .ejected { return result }
        }
        // Every local disk is ejected, as Finder and `diskutil eject` do:
        // most external SSDs and hard disks say their medium isn't
        // ejectable (it can't leave the drive), yet the device can.
        guard action == .eject, drive.kind != .network,
              let physical = DADiskCreateFromBSDName(kCFAllocatorDefault, session, drive.id) else { return .ejected }
        let result = await eject(physical)
        // A device that has no eject at all stays connected, unmounted.
        if case .failed(let status, _) = result, status == DAReturn(kDAReturnUnsupported) { return .ejected }
        return result
    }

    private func unmount(_ url: URL) async -> EjectResult {
        do {
            try await FileManager.default.unmountVolume(at: url, options: [.withoutUI])
            return .ejected
        } catch let error as NSError {
            if let pid = (error.userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] as? NSNumber)?.int32Value {
                return .busy(dissenter: pid > 0 ? pid : nil)
            }
            // Already gone: nothing left to unmount.
            if !FileManager.default.fileExists(atPath: url.path) || !Self.isMountPoint(url.path) { return .ejected }
            let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil }
            if posix == EBUSY { return .busy(dissenter: nil) }
            return .failed(status: Int32(error.code), message: error.localizedDescription)
        }
    }

    private func forceUnmount(_ url: URL) async -> EjectResult {
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else {
            return Self.isMountPoint(url.path) ? .failed(status: -1, message: nil) : .ejected
        }
        return await unmount(disk, options: DADiskUnmountOptions(kDADiskUnmountOptionForce))
    }

    /// Whether a volume is still mounted at the path.
    nonisolated static func isMountPoint(_ path: String) -> Bool {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return false }
        let mount = withUnsafeBytes(of: fs.f_mntonname) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return mount == path
    }

    private func unmount(_ disk: DADisk, options: DADiskUnmountOptions) async -> EjectResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<EjectResult, Never>) in
            let box = Unmanaged.passRetained(ResultBox(continuation)).toOpaque()
            DADiskUnmount(disk, options, { _, dissenter, context in
                Unmanaged<ResultBox>.fromOpaque(context!).takeRetainedValue().resume(Ejector.result(of: dissenter))
            }, box)
        }
    }

    private func eject(_ disk: DADisk) async -> EjectResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<EjectResult, Never>) in
            let box = Unmanaged.passRetained(ResultBox(continuation)).toOpaque()
            DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), { _, dissenter, context in
                Unmanaged<ResultBox>.fromOpaque(context!).takeRetainedValue().resume(Ejector.result(of: dissenter))
            }, box)
        }
    }

    nonisolated static func result(of dissenter: DADissenter?) -> EjectResult {
        guard let dissenter else { return .ejected }
        let status = DADissenterGetStatus(dissenter)
        // DiskArbitration packs a Unix errno as 0xC000 | errno.
        let unix = UInt32(bitPattern: status) & ~0x3FFF == 0xC000 ? Int32(UInt32(bitPattern: status) & 0x3FFF) : nil
        let busy = status == DAReturn(kDAReturnBusy) || status == DAReturn(kDAReturnExclusiveAccess) || unix == EBUSY
        if status == DAReturn(kDAReturnNotMounted) { return .ejected }
        if busy { return .busy(dissenter: nil) }
        let message = DADissenterGetStatusString(dissenter) as String?
        return .failed(status: status, message: message ?? unix.map { String(cString: strerror($0)) })
    }
}

/// Carries a continuation through DiskArbitration's C callback.
private final class ResultBox: @unchecked Sendable {
    let continuation: CheckedContinuation<EjectResult, Never>
    init(_ continuation: CheckedContinuation<EjectResult, Never>) { self.continuation = continuation }
    func resume(_ result: EjectResult) { continuation.resume(returning: result) }
}
