import AppKit
import Foundation
@testable import UnmountBar
@testable import UnmountBarCore

@MainActor
final class FakeSource: DriveSource {
    var drives: [Drive]
    init(_ drives: [Drive] = []) { self.drives = drives }
}

@MainActor
final class FakeControl: EjectControl {
    var ejectingIDs: Set<String> = []
    var activities: [String: DriveActivity] = [:]
    private(set) var ejected: [String] = []
    private(set) var unmounted: [String] = []
    private(set) var mounted: [String] = []
    private(set) var quits: [(pid_t, String)] = []

    var isBusy: Bool { !ejectingIDs.isEmpty }
    func isEjecting(_ id: String) -> Bool { ejectingIDs.contains(id) || activities[id] != nil }
    func activity(_ id: String) -> DriveActivity? { activities[id] ?? (ejectingIDs.contains(id) ? .ejecting : nil) }
    func unmount(_ drive: Drive) { unmounted.append(drive.id) }
    func mount(_ volume: VolumeInfo, of drive: Drive) { mounted.append(volume.id) }
    private(set) var mountedDrives: [String] = []
    func mount(_ drive: Drive) { mountedDrives.append(drive.id) }
    private(set) var unmountedVolumes: [String] = []
    func unmount(_ volume: VolumeInfo, of drive: Drive) { unmountedVolumes.append(volume.id) }
    private(set) var ejectedAll: [[String]] = []
    func eject(_ drive: Drive) { ejected.append(drive.id) }
    func ejectAll(_ drives: [Drive]) { ejectedAll.append(drives.map(\.id)) }
    func quit(_ blocker: Blocker, title: String) { quits.append((blocker.pid, title)) }
}

@MainActor
final class FakeLogin: LoginItemControl {
    var isEnabled = false
    private(set) var toggles = 0
    func toggle() {
        toggles += 1
        isEnabled.toggle()
    }
}

/// Eject services that replay scripted answers.
@MainActor
final class ScriptedServices: EjectServices {
    var ejectResults: [EjectResult]
    var scans: [[Blocker]]
    private(set) var terminated: [[pid_t]] = []
    private(set) var actions: [DriveAction] = []

    init(eject: [EjectResult], scans: [[Blocker]] = []) {
        ejectResults = eject
        self.scans = scans
    }

    func perform(_ action: DriveAction, on drive: Drive, force: Bool) async -> EjectResult {
        actions.append(action)
        return ejectResults.isEmpty ? .ejected : ejectResults.removeFirst()
    }

    func scan(_ drive: Drive, dissenter: pid_t?) async -> [Blocker] {
        scans.isEmpty ? [] : scans.removeFirst()
    }

    func terminate(_ blockers: [Blocker]) async -> Terminator.Outcome {
        terminated.append(blockers.map(\.pid))
        return .done
    }

    func forceQuit(_ blockers: [Blocker]) async -> Terminator.Outcome { .done }
    func pause(_ duration: Duration) async {}
}

/// Mount services that replay scripted answers and record the passwords.
@MainActor
final class ScriptedMounter: MountServices {
    var mounts: [MountResult]
    var unlocks: [UnlockResult]
    private(set) var passwords: [String] = []
    private(set) var mountCalls = 0

    init(mount: [MountResult] = [], unlock: [UnlockResult] = []) {
        mounts = mount
        unlocks = unlock
    }

    func mount(_ volume: VolumeInfo) async -> MountResult {
        mountCalls += 1
        return mounts.isEmpty ? .mounted : mounts.removeFirst()
    }

    func unlock(_ volume: VolumeInfo, password: String) async -> UnlockResult {
        passwords.append(password)
        return unlocks.isEmpty ? .unlocked : unlocks.removeFirst()
    }
}

/// Scans that return a script of results, one per call, then the last again.
final class ScanScript: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [[Blocker]]
    private var _calls: [(paths: [String], dissenter: pid_t?)] = []

    init(_ results: [[Blocker]]) { self.results = results }

    var calls: [(paths: [String], dissenter: pid_t?)] { lock.withLock { _calls } }

    func next(_ paths: [String], _ dissenter: pid_t?) -> [Blocker] {
        lock.withLock {
            _calls.append((paths, dissenter))
            return results.count > 1 ? results.removeFirst() : results.first ?? []
        }
    }
}

func makeDrive(id: String = "disk4", name: String = "Photos", kind: DriveKind = .usb, volumes: Int = 1) -> Drive {
    Drive(id: id, model: "WD Elements", kind: kind, isEjectable: kind != .network, volumes: (0..<volumes).map { i in
        VolumeInfo(bsdName: "\(id)s\(i + 1)", name: i == 0 ? name : "\(name) \(i + 1)", mountPath: "/Volumes/\(name)\(i == 0 ? "" : " \(i + 1)")",
                   format: "ExFAT", totalBytes: 2_000_000_000_000, availableBytes: 1_000_000_000_000, isReadOnly: false)
    })
}

func makeBlocker(_ pid: pid_t, _ name: String = "tool", privileged: Bool = false, writing: Bool = false) -> Blocker {
    Blocker(pid: pid, name: name, path: nil, isPrivileged: privileged,
            files: writing ? [OpenFile(path: "/Volumes/Photos/a.mov", isWritable: true)] : [],
            hasWorkingDirectory: false, isDissenter: false)
}

/// Waits, letting the main actor run, until the condition holds.
@MainActor
func until(_ timeout: Duration = .seconds(30), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

@MainActor
extension NSMenu {
    var titles: [String] { items.map { $0.isSeparatorItem ? "—" : $0.title } }

    func item(titled title: String) -> NSMenuItem? { items.first { $0.title == title } }

    /// Clicks the item, as the menu would.
    func click(_ title: String) {
        guard let i = items.firstIndex(where: { $0.title == title }) else { return }
        performActionForItem(at: i)
    }

    func open() {
        delegate?.menuNeedsUpdate?(self)
        delegate?.menuWillOpen?(self)
    }

    func close() { delegate?.menuDidClose?(self) }
}

/// PIDs no process has right now, so no real app lends them its name.
func unusedPIDs(_ count: Int) -> [pid_t] {
    var found: [pid_t] = []
    var pid: pid_t = 90_000
    while found.count < count {
        if kill(pid, 0) != 0, errno == ESRCH { found.append(pid) }
        pid += 1
    }
    return found
}

/// A drive whose volumes are connected but not mounted (`unmounted` of them).
func makeUnmountedDrive(id: String = "disk4", name: String = "Photos", kind: DriveKind = .usb, volumes: Int = 1,
                        unmounted: Int = 1, encrypted: Bool = false) -> Drive {
    let base = makeDrive(id: id, name: name, kind: kind, volumes: volumes)
    return Drive(id: id, model: base.model, kind: base.kind, isEjectable: true, volumes: base.volumes.enumerated().map { i, v in
        let off = i >= volumes - unmounted
        return VolumeInfo(bsdName: v.bsdName, name: v.name, mountPath: off ? nil : v.mountPath, format: v.format,
                          totalBytes: v.totalBytes, availableBytes: off ? nil : v.availableBytes, isReadOnly: false,
                          isEncrypted: off && encrypted)
    })
}
