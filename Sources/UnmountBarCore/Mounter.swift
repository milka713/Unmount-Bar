import DiskArbitration
import Foundation

public enum MountResult: Sendable, Equatable {
    case mounted
    /// An encrypted volume that is locked: macOS locks it again whenever it
    /// is unmounted, so it needs its password to be mounted.
    case needsPassword
    case failed(status: Int32, message: String?)
}

public enum UnlockResult: Sendable, Equatable {
    case unlocked
    /// The password was wrong, or the volume could not be unlocked; what
    /// macOS said.
    case failed(message: String)
}

/// Mounts the volumes of a connected drive again, through DiskArbitration
/// as Disk Utility does. No administrator rights are needed for an external
/// disk of the user logged in.
@MainActor
public final class Mounter {
    private let session: DASession

    public init() {
        session = DASessionCreate(kCFAllocatorDefault)!
        DASessionSetDispatchQueue(session, .main)
    }

    public func mount(_ volume: VolumeInfo) async -> MountResult {
        guard let bsd = volume.bsdName,
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd) else {
            return .failed(status: -1, message: nil)
        }
        // Locked (macOS locks an encrypted volume whenever it is
        // unmounted): only its password opens it. Any other failure is
        // told as it is, never taken for a missing password.
        if PhysicalDisk.isLocked(disk) { return .needsPassword }
        // Mounted already (from Disk Utility, or a moment before the list
        // caught up): what was asked for is done.
        if Self.isMounted(disk) { return .mounted }
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<MountResult, Never>) in
            let box = Unmanaged.passRetained(MountBox(continuation)).toOpaque()
            DADiskMount(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), { _, dissenter, context in
                Unmanaged<MountBox>.fromOpaque(context!).takeRetainedValue().resume(Mounter.result(of: dissenter))
            }, box)
        }
        // Refused because another mount of it got there first: mounted.
        if case .failed = result, Self.isMounted(disk) { return .mounted }
        return result
    }

    nonisolated static func isMounted(_ disk: DADisk) -> Bool {
        (DADiskCopyDescription(disk) as? [String: Any])?[kDADiskDescriptionVolumePathKey as String] != nil
    }

    /// Unlocks an encrypted APFS volume without mounting it. There is no
    /// public API for this, so it goes through Apple's own `diskutil`, the
    /// tool Apple points to; the password reaches it on its standard input,
    /// never in its arguments, and is kept nowhere.
    public func unlock(_ volume: VolumeInfo, password: String) async -> UnlockResult {
        guard let bsd = volume.bsdName else { return .failed(message: "") }
        let result = await Tool.run("/usr/sbin/diskutil", ["apfs", "unlockVolume", bsd, "-stdinpassphrase", "-nomount"],
                                    input: Data(password.utf8))
        return result.status == 0 ? .unlocked : .failed(message: Self.unlockMessage(result.output))
    }

    /// What diskutil said, without its progress lines.
    nonisolated static func unlockMessage(_ output: String) -> String {
        output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Unlocking any cryptographic user") }
            .joined(separator: " ")
    }

    nonisolated static func result(of dissenter: DADissenter?) -> MountResult {
        guard let dissenter else { return .mounted }
        let status = DADissenterGetStatus(dissenter)
        let unix = UInt32(bitPattern: status) & ~0x3FFF == 0xC000 ? Int32(UInt32(bitPattern: status) & 0x3FFF) : nil
        let message = DADissenterGetStatusString(dissenter) as String?
        return .failed(status: status, message: message ?? unix.map { String(cString: strerror($0)) })
    }
}

/// Carries a continuation through DiskArbitration's C callback.
private final class MountBox: @unchecked Sendable {
    let continuation: CheckedContinuation<MountResult, Never>
    init(_ continuation: CheckedContinuation<MountResult, Never>) { self.continuation = continuation }
    func resume(_ result: MountResult) { continuation.resume(returning: result) }
}
