import AppKit
import UserNotifications
import UnmountBarCore

/// Unmount Bar: the menu bar item for external disks.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var monitor: VolumeMonitor!
    private var coordinator: EjectCoordinator!
    private var menu: StatusMenu!
    private var updater: Updater!
    private var updateWindow: UpdateWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        monitor = VolumeMonitor()
        coordinator = EjectCoordinator(services: SystemEjectServices(ejector: Ejector()), mounter: Mounter())
        updater = Updater.live(gate: coordinator)
        menu = StatusMenu(monitor: monitor, coordinator: coordinator, updates: updater)
        updateWindow = UpdateWindow(updater: updater)
        updateWindow.willShow = { [weak self] in self?.menu.close() }
        monitor.onChange = { [weak self] in self?.menu.refresh() }
        coordinator.onChange = { [weak self] in self?.menu.refresh() }
        coordinator.onFinished = { [weak self] drive, action, outcome in self?.menu.finished(drive, outcome, action: action) }
        coordinator.willAlert = { [weak self] in self?.menu.close() }
        monitor.start()
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    /// An update under way is stopped cleanly first: nothing half done,
    /// nothing downloaded left behind.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let updater, updater.isWorking, !updater.isRelaunching else { return .terminateNow }
        Task {
            await updater.stopForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Show the "can be unplugged" banner even though Unmount Bar is, as an
    /// agent, always the frontmost app's neighbour rather than behind it.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
}

let app = NSApplication.shared
// No Dock icon, no menu bar of its own (also set by LSUIElement in the
// bundle); this covers `swift run` too.
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
