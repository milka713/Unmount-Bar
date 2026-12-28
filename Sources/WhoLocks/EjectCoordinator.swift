import AppKit
import UserNotifications
import WhoLocksCore

/// Runs ejects from the menu: one flow per drive, the menu told when one
/// starts or ends, a notification when the drive can be unplugged.
@MainActor
final class EjectCoordinator: EjectControl {
    /// What the coordinator shows the user, replaceable in tests.
    struct UI {
        var ask: @MainActor (BlockedContext) -> BlockedChoice
        var showFailure: @MainActor (Drive, String?) -> Void
        var confirmQuit: @MainActor (_ title: String, _ privileged: Bool) -> Bool
        var ejected: @MainActor (Drive) -> Void

        static let live = UI(ask: BlockedAlert.ask, showFailure: BlockedAlert.showFailure,
                             confirmQuit: BlockedAlert.confirmQuit, ejected: Notifier.ejected)
    }

    private(set) var ejecting: Set<String> = []
    var onChange: (@MainActor () -> Void)?
    /// An eject ended; told before `onChange`.
    var onFinished: (@MainActor (Drive, FlowOutcome) -> Void)?
    /// An alert is about to show: the menu must close first.
    var willAlert: (@MainActor () -> Void)?
    private let services: any EjectServices
    private let ui: UI

    init(services: any EjectServices, ui: UI = .live) {
        self.services = services
        self.ui = ui
    }

    var isBusy: Bool { !ejecting.isEmpty }
    func isEjecting(_ id: String) -> Bool { ejecting.contains(id) }

    func eject(_ drive: Drive) { start(drive) }

    /// Starts the drive's eject unless one is running; the task ends with it.
    @discardableResult
    func start(_ drive: Drive) -> Task<FlowOutcome, Never>? {
        guard !ejecting.contains(drive.id) else { return nil }
        ejecting.insert(drive.id)
        onChange?()
        return Task {
            let flow = EjectFlow(services: services) { [weak self] context in
                self?.willAlert?()
                return (self?.ui.ask ?? { _ in .cancel })(context)
            }
            let outcome = await flow.run(drive)
            ejecting.remove(drive.id)
            onFinished?(drive, outcome)
            onChange?()
            switch outcome {
            case .ejected: ui.ejected(drive)
            case .cancelled: break
            case .failed(let message):
                willAlert?()
                ui.showFailure(drive, message)
            }
            return outcome
        }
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
        willAlert?()
        guard ui.confirmQuit(title, blocker.isPrivileged) else { return nil }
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
