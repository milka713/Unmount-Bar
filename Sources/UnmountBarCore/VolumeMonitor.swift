import AppKit
import DiskArbitration
import Foundation

/// Keeps the list of external drives current. It is driven by events alone:
/// DiskArbitration says when a disk appears, goes, or is mounted or
/// unmounted, and NSWorkspace when a volume is renamed. Nothing polls, and
/// nothing reads from the disks.
@MainActor
public final class VolumeMonitor {
    public private(set) var drives: [Drive] = []
    /// Called on the main actor whenever `drives` changes.
    public var onChange: (@MainActor () -> Void)?

    public let session: DASession
    private var pending: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    public init() {
        session = DASessionCreate(kCFAllocatorDefault)!
    }

    public func start() {
        DASessionSetDispatchQueue(session, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { _, context in
            VolumeMonitor.from(context).scheduleRefresh()
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { _, context in
            VolumeMonitor.from(context).scheduleRefresh()
        }, context)
        // Mounts and unmounts change the volume path.
        let watch = [kDADiskDescriptionVolumePathKey, kDADiskDescriptionVolumeNameKey] as CFArray
        DARegisterDiskDescriptionChangedCallback(session, nil, watch, { _, _, context in
            VolumeMonitor.from(context).scheduleRefresh()
        }, context)

        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            })
        }
        refresh()
    }

    /// DiskArbitration's callbacks run on the main queue (set above).
    nonisolated private static func from(_ context: UnsafeMutableRawPointer?) -> VolumeMonitor {
        let address = UInt(bitPattern: context)
        return MainActor.assumeIsolated {
            Unmanaged<VolumeMonitor>.fromOpaque(UnsafeRawPointer(bitPattern: address)!).takeUnretainedValue()
        }
    }

    /// One disk brings several events at once (the disk, its partitions,
    /// the mount). They are folded into one refresh.
    public func scheduleRefresh() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    public func refresh() {
        let now = DriveCatalog.snapshot(session: session)
        guard now != drives else { return }
        drives = now
        onChange?()
    }
}
