import AppKit
import Testing
@testable import UnmountBar
@testable import UnmountBarCore

/// Opens the real menu on screen and changes it while it is open, as
/// ejects and unmounts do, to see whether macOS keeps it open. It takes the
/// screen for a few seconds, so it runs only with WL_MENU_PROBE=1.
@MainActor
@Suite("Menu probe", .serialized, .enabled(if: ProcessInfo.processInfo.environment["WL_MENU_PROBE"] == "1"))
struct MenuProbeTests {
    /// Runs `steps` one after another, `gap` apart, while the menu is open;
    /// true if the menu was still open after the last.
    func staysOpen(_ status: StatusMenu, gap: TimeInterval = 0.4, _ steps: [@MainActor () -> Void]) -> Bool {
        var closedEarly = false
        var done = false
        let token = NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: status.menu,
                                                           queue: nil) { _ in
            MainActor.assumeIsolated { if !done { closedEarly = true } }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        for (i, step) in steps.enumerated() {
            let t = Timer(timeInterval: gap * Double(i + 1), repeats: false) { _ in MainActor.assumeIsolated { step() } }
            RunLoop.main.add(t, forMode: .common)
        }
        let end = Timer(timeInterval: gap * Double(steps.count + 2), repeats: false) { _ in
            MainActor.assumeIsolated {
                done = true
                status.menu.cancelTracking()
            }
        }
        RunLoop.main.add(end, forMode: .common)
        status.menu.popUp(positioning: nil, at: NSPoint(x: 300, y: 600), in: nil)
        return !closedEarly
    }

    func make(_ drives: [Drive]) -> (StatusMenu, FakeSource, FakeControl) {
        _ = NSApplication.shared
        let source = FakeSource(drives), control = FakeControl()
        let status = StatusMenu(monitor: source, coordinator: control, loginItem: FakeLogin(), scan: { _ in [] },
                                confirmEjectAll: { _ in true })
        return (status, source, control)
    }

    @Test func probeIsSensitive() {
        let (status, _, _) = make([makeDrive()])
        defer { status.remove() }
        #expect(!staysOpen(status, [{ status.driveMenus["disk4"]?.close() }]), "cancelling a submenu's tracking closes all")
    }

    @Test func unmountFromTheRow() {
        let (status, source, control) = make([makeDrive()])
        defer { status.remove() }
        let open = staysOpen(status, [
            { control.activities["disk4"] = .unmounting; status.refresh() },
            { control.activities["disk4"] = nil; status.finished(makeDrive(), .ejected, action: .unmount); status.refresh() },
            { source.drives = [makeUnmountedDrive()]; status.refresh() },
        ])
        #expect(open)
    }

    @Test func unmountWithTheSubmenuBuilt() {
        let (status, source, control) = make([makeDrive()])
        defer { status.remove() }
        let sub = status.driveMenus["disk4"]!
        let open = staysOpen(status, [
            { sub.menuNeedsUpdate(sub.menu); sub.menuWillOpen(sub.menu) },
            { control.activities["disk4"] = .unmounting; status.refresh() },
            { control.activities["disk4"] = nil; status.refresh() },
            { source.drives = [makeUnmountedDrive()]; status.refresh() },
            { source.drives = [makeDrive()]; status.refresh() },
        ])
        sub.menuDidClose(sub.menu)
        #expect(open)
    }

    @Test func ejectAndFold() {
        let (status, source, control) = make([makeDrive(), makeDrive(id: "disk6", name: "Backup")])
        defer { status.remove() }
        let open = staysOpen(status, gap: 0.5, [
            { control.activities["disk4"] = .ejecting; status.refresh() },
            { control.activities["disk4"] = nil; status.finished(makeDrive(), .ejected); status.refresh() },
            { source.drives = [makeDrive(id: "disk6", name: "Backup")]; status.refresh() },
            {},
            {},
        ])
        #expect(open)
    }
}

/// The same, with a real disk: WL_MENU_PROBE_DISK names a mounted external
/// volume's physical disk (`disk8`). It is unmounted and mounted again
/// through the real coordinator while the menu is open.
@MainActor
@Suite("Menu probe, real disk", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["WL_MENU_PROBE_DISK"] != nil))
struct RealDiskProbeTests {
    @Test(arguments: [false, true])
    func realUnmountKeepsTheMenuOpen(_ submenu: Bool) async throws {
        _ = NSApplication.shared
        let id = ProcessInfo.processInfo.environment["WL_MENU_PROBE_DISK"]!
        let monitor = VolumeMonitor()
        monitor.start()
        await monitor.refresh().value
        var log: [String] = []
        let coordinator = EjectCoordinator(services: SystemEjectServices(ejector: Ejector()), mounter: Mounter(),
                                           ui: EjectCoordinator.UI(ask: { _ in log.append("ASKED"); return .cancel },
                                                                   showFailure: { _, m in log.append("FAILED \(m ?? "")") },
                                                                   confirmQuit: { _, _ in false }, ejected: { _ in },
                                                                   askPassword: { _, _ in log.append("PASSWORD"); return nil },
                                                                   showMountFailure: { _, m in log.append("MOUNTFAIL \(m ?? "")") }))
        let status = StatusMenu(monitor: monitor, coordinator: coordinator, loginItem: FakeLogin(),
                                confirmEjectAll: { _ in false })
        defer { status.remove() }
        monitor.onChange = {
            log.append("monitor: " + monitor.drives.filter { $0.id == id }.map { "\($0.volumes.map { "\($0.name):\($0.isMounted)" })" }.joined())
            status.refresh()
        }
        coordinator.onChange = { log.append("activity: \(String(describing: coordinator.activity(id)))"); status.refresh() }
        coordinator.onFinished = { d, a, o in log.append("finished \(a) \(o)"); status.finished(d, o, action: a) }
        coordinator.willAlert = { log.append("WILL ALERT"); status.close() }
        let drive = try #require(monitor.drives.first { $0.id == id })
        #expect(drive.isMounted, "mount the disk first")

        let shown = submenu ? status.driveMenus[id]!.menu : status.menu
        var closedAt: String?
        let token = NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: shown,
                                                           queue: nil) { _ in
            MainActor.assumeIsolated { if closedAt == nil { closedAt = log.last ?? "start" } }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        var finishedAll = false
        let steps: [(TimeInterval, @MainActor () -> Void)] = [
            (0.6, { log.append("-> unmount"); coordinator.unmount(monitor.drives.first { $0.id == id }!) }),
            (6.0, { finishedAll = true; shown.cancelTracking() }),
        ]
        for (at, step) in steps {
            RunLoop.main.add(Timer(timeInterval: at, repeats: false) { _ in MainActor.assumeIsolated { step() } }, forMode: .common)
        }
        // Opened from the run loop, as a click on the menu bar opens it, not
        // from inside this test's own main-queue job (which would hold back
        // every other job on the main actor while the menu is open).
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            RunLoop.main.add(Timer(timeInterval: 0.05, repeats: false) { _ in
                MainActor.assumeIsolated {
                    shown.popUp(positioning: nil, at: NSPoint(x: 300, y: 600), in: nil)
                    done.resume()
                }
            }, forMode: .common)
        }
        print("PROBE submenu=\(submenu) items now: \(shown.items.map(\.title))")
        print("PROBE LOG:\n" + log.joined(separator: "\n"))
        print("PROBE closed early at: \(finishedAll && closedAt == log.last ? "never" : closedAt ?? "never")")
        #expect(finishedAll)
    }
}
