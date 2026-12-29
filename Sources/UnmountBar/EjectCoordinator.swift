import AppKit
import UserNotifications
import UnmountBarCore

/// What is being done to a drive.
enum DriveActivity: Sendable, Equatable {
    case ejecting, unmounting, mounting

    var text: String {
        switch self {
        case .ejecting: String(localized: "Ejecting…", bundle: .app)
        case .unmounting: String(localized: "Unmounting…", bundle: .app)
        case .mounting: String(localized: "Mounting…", bundle: .app)
        }
    }
}

/// The volume side of the system: mounting and unlocking. The real one is
/// `Mounter`; tests use their own.
@MainActor
protocol MountServices {
    func mount(_ volume: VolumeInfo) async -> MountResult
    func unlock(_ volume: VolumeInfo, password: String) async -> UnlockResult
}

extension Mounter: MountServices {}

/// Runs ejects, unmounts and mounts from the menu: one at a time per drive,
/// the menu told when one starts or ends, a notification when the drive can
/// be unplugged.
@MainActor
final class EjectCoordinator: EjectControl {
    /// What the coordinator shows the user, replaceable in tests.
    struct UI {
        var ask: @MainActor (BlockedContext) -> BlockedChoice
        var showFailure: @MainActor (Drive, String?) -> Void
        var confirmQuit: @MainActor (_ title: String, _ privileged: Bool) -> Bool
        var ejected: @MainActor (Drive) -> Void
        /// An encrypted volume's password; nil if cancelled.
        var askPassword: @MainActor (VolumeInfo, _ error: String?) -> String?
        var showMountFailure: @MainActor (VolumeInfo, String?) -> Void

        static let live = UI(ask: BlockedAlert.ask, showFailure: BlockedAlert.showFailure,
                             confirmQuit: BlockedAlert.confirmQuit, ejected: Notifier.ejected,
                             askPassword: BlockedAlert.askPassword, showMountFailure: BlockedAlert.showMountFailure)
    }

    /// What is being done to each drive, by id.
    private(set) var activities: [String: DriveActivity] = [:]
    var ejecting: Set<String> { Set(activities.keys) }
    var onChange: (@MainActor () -> Void)?
    /// An eject or unmount ended; told before `onChange`.
    var onFinished: (@MainActor (Drive, DriveAction, FlowOutcome) -> Void)?
    /// An alert is about to show: the menu must close first.
    var willAlert: (@MainActor () -> Void)?
    private let services: any EjectServices
    private let mounter: any MountServices
    private let ui: UI

    init(services: any EjectServices, mounter: any MountServices, ui: UI = .live) {
        self.services = services
        self.mounter = mounter
        self.ui = ui
    }

    var isBusy: Bool { !activities.isEmpty || asking }
    /// A question about ending a process is on screen.
    private var asking = false
    /// An update is putting the new version in place: nothing new starts.
    private(set) var isHeld = false

    func hold() -> Bool {
        guard !isBusy else { return false }
        isHeld = true
        return true
    }

    func release() { isHeld = false }
    func isEjecting(_ id: String) -> Bool { activities[id] != nil }
    func activity(_ id: String) -> DriveActivity? { activities[id] }

    func eject(_ drive: Drive) { start(drive) }
    func unmount(_ drive: Drive) { start(drive, action: .unmount) }

    /// One volume unmounted, the rest of the drive left as it is.
    func unmount(_ volume: VolumeInfo, of drive: Drive) {
        start(Drive(id: drive.id, model: drive.model, kind: drive.kind, isEjectable: drive.isEjectable,
                    volumes: [volume]), action: .unmount)
    }

    /// Starts the drive's eject (or unmount) unless something is already
    /// being done to it; the task ends with it.
    @discardableResult
    func start(_ drive: Drive, action: DriveAction = .eject) -> Task<FlowOutcome, Never>? {
        guard activities[drive.id] == nil, !isHeld else { return nil }
        activities[drive.id] = action == .eject ? .ejecting : .unmounting
        onChange?()
        return Task {
            let flow = EjectFlow(services: services, action: action) { [weak self] context in
                self?.willAlert?()
                return (self?.ui.ask ?? { _ in .cancel })(context)
            }
            let outcome = await flow.run(drive)
            activities[drive.id] = nil
            onFinished?(drive, action, outcome)
            onChange?()
            switch outcome {
            case .ejected: if action == .eject { ui.ejected(drive) }
            case .cancelled: break
            case .failed(let message):
                willAlert?()
                ui.showFailure(drive, message)
            }
            return outcome
        }
    }

    func mount(_ volume: VolumeInfo, of drive: Drive) { startMount([volume], of: drive) }
    func mount(_ drive: Drive) { startMount(drive.unmountedVolumes, of: drive) }

    /// Mounts the volumes one after another; an encrypted one asks for its
    /// password, again after a wrong one, until it mounts or the user
    /// cancels. True if every one mounted.
    @discardableResult
    func startMount(_ volumes: [VolumeInfo], of drive: Drive) -> Task<Bool, Never>? {
        guard activities[drive.id] == nil, !volumes.isEmpty, !isHeld else { return nil }
        activities[drive.id] = .mounting
        onChange?()
        return Task {
            var all = true
            for volume in volumes {
                let result = await mountOne(volume)
                if case .failed(_, let message) = result {
                    willAlert?()
                    ui.showMountFailure(volume, message)
                }
                all = all && result == .mounted
            }
            activities[drive.id] = nil
            onChange?()
            return all
        }
    }

    private func mountOne(_ volume: VolumeInfo) async -> MountResult {
        var result = await mounter.mount(volume)
        var error: String?
        while result == .needsPassword {
            willAlert?()
            guard let password = ui.askPassword(volume, error) else { return .needsPassword }
            switch await mounter.unlock(volume, password: password) {
            case .unlocked:
                result = await mounter.mount(volume)
                // Unlocked, yet it would not mount: not the password.
                if result == .needsPassword { result = .failed(status: -1, message: nil) }
            case .failed(let message):
                error = message
            }
        }
        return result
    }

    func ejectAll(_ drives: [Drive]) { startAll(drives) }

    /// One drive after another, so their questions never overlap.
    @discardableResult
    func startAll(_ drives: [Drive]) -> Task<[FlowOutcome], Never> {
        Task {
            var outcomes: [FlowOutcome] = []
            for drive in drives {
                if let task = start(drive) { outcomes.append(await task.value) }
            }
            return outcomes
        }
    }

    func quit(_ blocker: Blocker, title: String) { confirmAndQuit(blocker, title: title) }

    /// One process, from a drive's menu, after the user confirms.
    @discardableResult
    func confirmAndQuit(_ blocker: Blocker, title: String) -> Task<Terminator.Outcome, Never>? {
        guard !isHeld else { return nil }
        willAlert?()
        asking = true
        let confirmed = ui.confirmQuit(title, blocker.isPrivileged)
        asking = false
        guard confirmed else { return nil }
        return Task { await services.terminate([blocker]) }
    }
}

/// "You can unplug the disk now."
@MainActor
enum Notifier {
    static func ejected(_ drive: Drive) {
        // UserNotifications needs a bundle (not `swift run`).
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        let request = UNNotificationRequest(identifier: "ejected-\(drive.id)", content: content(for: drive), trigger: nil)
        Task {
            guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            try? await center.add(request)
        }
    }

    static func content(for drive: Drive) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = drive.kind == .network
            ? String(localized: "“\(drive.displayName)” disconnected", bundle: .app)
            : String(localized: "“\(drive.displayName)” can be unplugged", bundle: .app)
        if drive.kind != .network, drive.kind != .diskImage {
            content.body = String(localized: "The disk has been ejected safely.", bundle: .app)
        }
        return content
    }
}
