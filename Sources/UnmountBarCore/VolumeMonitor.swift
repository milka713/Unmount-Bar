import AppKit
import DiskArbitration
import Foundation

/// Keeps the list of external drives current. It is driven by events alone:
/// DiskArbitration says when a disk appears, goes, or is mounted or
/// unmounted, and NSWorkspace when a volume is renamed. Nothing polls, and
/// nothing reads from the disks. The list is read off the main thread: a
/// network share whose server has gone can keep a read waiting for a long
/// time, and the menu must not wait with it.
@MainActor
public final class VolumeMonitor {
    public private(set) var drives: [Drive] = []
    /// Called on the main actor whenever `drives` changes.
    public var onChange: (@MainActor () -> Void)?

    public let session: DASession
    private var pending: Task<Void, Never>?
    /// The read under way, if any, and whether an event came during it.
    private var reading: Task<Void, Never>?
    private var readAgain = false
    private var observers: [NSObjectProtocol] = []

    /// Reads the drives, off the main thread; a test gives its own.
    public typealias Read = @Sendable () -> [Drive]
    private let read: Read

    public init(read: @escaping Read = { DriveCatalog.snapshot(session: DASessionCreate(kCFAllocatorDefault)!) }) {
        session = DASessionCreate(kCFAllocatorDefault)!
        self.read = read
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

    /// Reads the drives again. One read at a time: events during it bring
    /// one more read after it. The task ends when `drives` is current.
    @discardableResult
    public func refresh() -> Task<Void, Never> {
        if let reading {
            readAgain = true
            return reading
        }
        let read = read
        let task = Task { [weak self] in
            var again = true
            while again {
                self?.readAgain = false
                let now = await Task.detached(priority: .userInitiated) { read() }.value
                guard let self else { return }
                if now != drives {
                    drives = now
                    onChange?()
                }
                again = readAgain
            }
            self?.reading = nil
        }
        reading = task
        return task
    }
}
