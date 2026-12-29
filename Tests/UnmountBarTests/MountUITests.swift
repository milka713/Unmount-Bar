import AppKit
import Testing
@testable import UnmountBar
@testable import UnmountBarCore

@MainActor
@Suite("Mount and unmount")
struct MountUITests {
    final class Seen {
        var passwords: [String?] = []
        var passwordErrors: [String?] = []
        var mountFailures: [String?] = []
        var ejected: [String] = []
        var failures: [String?] = []
        var asked: [DriveAction] = []
    }

    func ui(_ seen: Seen) -> EjectCoordinator.UI {
        EjectCoordinator.UI(
            ask: { seen.asked.append($0.action); return .cancel },
            showFailure: { _, m in seen.failures.append(m) },
            confirmQuit: { _, _ in true },
            ejected: { seen.ejected.append($0.id) },
            askPassword: { _, error in
                seen.passwordErrors.append(error)
                return seen.passwords.isEmpty ? nil : seen.passwords.removeFirst()
            },
            showMountFailure: { _, m in seen.mountFailures.append(m) })
    }

    // MARK: Coordinator

    @Test func unmountKeepsQuietAndReportsTheAction() async {
        let seen = Seen()
        let services = ScriptedServices(eject: [.ejected])
        let c = EjectCoordinator(services: services, mounter: ScriptedMounter(), ui: ui(seen))
        var finished: [DriveAction] = []
        c.onFinished = { _, action, _ in finished.append(action) }
        let task = c.start(makeDrive(), action: .unmount)
        #expect(c.activity("disk4") == .unmounting)
        #expect(c.isEjecting("disk4"))
        #expect(await task?.value == .ejected)
        #expect(services.actions == [.unmount])
        #expect(finished == [.unmount])
        #expect(seen.ejected.isEmpty, "no “can be unplugged” notice: it is still connected")
        #expect(c.activity("disk4") == nil)
        c.unmount(makeDrive(id: "disk6"))
        #expect(await until { services.actions.count == 2 })
    }

    @Test func busyUnmountAsksAboutUnmounting() async {
        let seen = Seen()
        let services = ScriptedServices(eject: [.busy(dissenter: nil), .busy(dissenter: nil), .busy(dissenter: nil)],
                                        scans: [[makeBlocker(5)]])
        let c = EjectCoordinator(services: services, mounter: ScriptedMounter(), ui: ui(seen))
        #expect(await c.start(makeDrive(), action: .unmount)?.value == .cancelled)
        #expect(seen.asked == [.unmount])
    }

    @Test func plainMount() async {
        let seen = Seen()
        let mounter = ScriptedMounter(mount: [.mounted])
        let c = EjectCoordinator(services: ScriptedServices(eject: []), mounter: mounter, ui: ui(seen))
        let drive = makeUnmountedDrive()
        var changes: [DriveActivity?] = []
        c.onChange = { changes.append(c.activity("disk4")) }
        let task = c.startMount(drive.volumes[0], of: drive)
        #expect(c.startMount(drive.volumes[0], of: drive) == nil, "one thing at a time per drive")
        #expect(c.start(drive) == nil)
        #expect(await task?.value == true)
        #expect(changes == [.mounting, nil])
        #expect(mounter.mountCalls == 1)
        #expect(mounter.passwords.isEmpty)
        #expect(seen.passwordErrors.isEmpty)
        #expect(seen.mountFailures.isEmpty)
    }

    @Test func encryptedMountAsksAgainAfterAWrongPassword() async {
        let seen = Seen()
        seen.passwords = ["bad", "good"]
        let mounter = ScriptedMounter(mount: [.needsPassword, .mounted],
                                      unlock: [.failed(message: "Passphrase incorrect"), .unlocked])
        let c = EjectCoordinator(services: ScriptedServices(eject: []), mounter: mounter, ui: ui(seen))
        var alerts = 0
        c.willAlert = { alerts += 1 }
        let drive = makeUnmountedDrive(encrypted: true)
        #expect(await c.startMount(drive.volumes[0], of: drive)?.value == true)
        #expect(mounter.passwords == ["bad", "good"])
        #expect(seen.passwordErrors == [nil, "Passphrase incorrect"])
        #expect(alerts == 2, "the menu closes before each prompt")
        #expect(seen.mountFailures.isEmpty)
    }

    @Test func cancelledPasswordIsQuiet() async {
        let seen = Seen()
        let mounter = ScriptedMounter(mount: [.needsPassword])
        let c = EjectCoordinator(services: ScriptedServices(eject: []), mounter: mounter, ui: ui(seen))
        let drive = makeUnmountedDrive(encrypted: true)
        #expect(await c.startMount(drive.volumes[0], of: drive)?.value == false)
        #expect(mounter.passwords.isEmpty)
        #expect(seen.mountFailures.isEmpty)
        #expect(!c.isBusy)
    }

    @Test func unlockedButNotMountedIsAFailure() async {
        let seen = Seen()
        seen.passwords = ["good"]
        let mounter = ScriptedMounter(mount: [.needsPassword, .needsPassword], unlock: [.unlocked])
        let c = EjectCoordinator(services: ScriptedServices(eject: []), mounter: mounter, ui: ui(seen))
        let drive = makeUnmountedDrive(encrypted: true)
        #expect(await c.startMount(drive.volumes[0], of: drive)?.value == false)
        #expect(seen.mountFailures == [nil])
    }

    @Test func mountFailureIsShown() async {
        let seen = Seen()
        let mounter = ScriptedMounter(mount: [.failed(status: 1, message: "Damaged")])
        let c = EjectCoordinator(services: ScriptedServices(eject: []), mounter: mounter, ui: ui(seen))
        var alerts = 0
        c.willAlert = { alerts += 1 }
        let drive = makeUnmountedDrive()
        c.mount(drive.volumes[0], of: drive)
        #expect(await until { seen.mountFailures == ["Damaged"] })
        #expect(alerts == 1)
    }

    // MARK: Drive menu

    @Test func mountedDriveOffersUnmount() {
        let control = FakeControl()
        let menu = DriveMenu(drive: makeDrive(), coordinator: control, scan: { _ in [] })
        menu.menu.delegate?.menuNeedsUpdate?(menu.menu)
        #expect(menu.menu.titles.prefix(2) == ["Eject “Photos”", "Unmount “Photos”"])
        let unmount = menu.menu.items[1] as? RowItem<ActionRowView>
        #expect(unmount?.row.toolTip == "The disk stays connected and can be mounted again.")
        unmount?.row.click(at: .zero)
        #expect(control.unmounted == ["disk4"])
        #expect(control.ejected.isEmpty)
    }

    @Test func networkShareHasNoUnmount() {
        let menu = DriveMenu(drive: makeDrive(kind: .network), coordinator: FakeControl(), scan: { _ in [] })
        menu.menu.delegate?.menuNeedsUpdate?(menu.menu)
        #expect(!menu.menu.titles.contains { $0.hasPrefix("Unmount") })
    }

    @Test func unmountedDriveOffersMountOnly() async {
        let control = FakeControl()
        let script = ScanScript([[makeBlocker(4)]])
        let menu = DriveMenu(drive: makeUnmountedDrive(encrypted: true), coordinator: control,
                             scan: { script.next($0, nil) }, interval: .milliseconds(20))
        menu.menu.open()
        #expect(menu.menu.titles == ["Eject “Photos”", "—", "Volumes", "Mount “Photos”"])
        #expect(await until { menu.blockers == [] }, "nothing mounted: nothing to scan")
        #expect(script.calls.isEmpty)
        let mount = menu.menu.items[3] as? RowItem<ActionRowView>
        #expect(mount?.row.toolTip == "Encrypted: asks for its password")
        mount?.row.click(at: .zero)
        #expect(control.mounted == ["disk4s1"])
        menu.menu.close()
    }

    @Test func partlyMountedDrive() {
        let control = FakeControl()
        let drive = makeUnmountedDrive(volumes: 2, unmounted: 1)
        let menu = DriveMenu(drive: drive, coordinator: control, scan: { _ in [] })
        menu.menu.open()
        defer { menu.menu.close() }
        #expect(menu.menu.titles.prefix(6) == ["Eject “Photos, Photos 2”", "Unmount “Photos, Photos 2”", "—",
                                               "Volumes", "Photos", "Mount “Photos 2”"])
        #expect(menu.menu.titles.contains("In Use By"))
        let mount = menu.menu.items[5] as? RowItem<ActionRowView>
        #expect(mount?.row.toolTip == nil)

        // While it mounts, the rows wait.
        menu.update(drive: drive, activity: .mounting)
        #expect(menu.menu.titles.first == "Mounting…")
        let waiting = menu.menu.items.first { $0.title == "Mount “Photos 2”" } as? RowItem<ActionRowView>
        #expect(waiting?.row.isEnabled == false)
        #expect(waiting?.row.accessibilityPerformPress() == false)
        #expect(control.mounted.isEmpty)
    }

    // MARK: Rows and the status menu

    @Test func rowShowsWhatIsHappening() {
        let row = DriveRowView(drive: makeDrive())
        row.update(drive: makeDrive(), activity: .unmounting)
        #expect(row.state == .ejecting)
        #expect(row.subtitle.stringValue == "Unmounting…")
        row.update(drive: makeDrive(), activity: .mounting)
        #expect(row.subtitle.stringValue == "Mounting…")
        row.update(drive: makeUnmountedDrive(), activity: nil)
        #expect(row.state == .idle)
        #expect(row.subtitle.stringValue.hasSuffix("Not mounted"))
        #expect(row.icon.alphaValue < 1)
        row.update(drive: makeDrive(), activity: nil)
        #expect(row.icon.alphaValue == 1)
    }

    // MARK: Alerts

    @Test func blockedUnmountAlert() {
        let context = BlockedContext(drive: makeDrive(), action: .unmount, stage: .blocked,
                                     blockers: [makeBlocker(11, "vlc")], dissenter: nil)
        let p = BlockedAlert.prepare(context, scan: { _, _ in [] })
        #expect(p.alert.messageText == "“Photos” can’t be unmounted")
        #expect(p.alert.informativeText.contains("then unmount the disk"))
        #expect(p.alert.buttons.map(\.title) == ["Quit Programs and Unmount", "Cancel"])

        let still = BlockedAlert.prepare(BlockedContext(drive: makeDrive(), action: .unmount, stage: .stillRunning,
                                                        blockers: [makeBlocker(11)], dissenter: nil), scan: { _, _ in [] })
        #expect(still.alert.buttons.map(\.title) == ["Force Quit and Unmount", "Cancel", "Unmount Anyway"])

        let unknown = BlockedAlert.prepare(BlockedContext(drive: makeDrive(), action: .unmount, stage: .unknownBlocker,
                                                          blockers: [], dissenter: nil), scan: { _, _ in [] })
        #expect(unknown.alert.informativeText.contains("Unmounting anyway"))
        #expect(unknown.alert.buttons.map(\.title) == ["Try Again", "Cancel", "Unmount Anyway"])

        let force = BlockedAlert.forceAlert(makeDrive(), action: .unmount)
        #expect(force.messageText == "Unmount “Photos” anyway?")
        #expect(force.buttons.map(\.title) == ["Unmount Anyway", "Cancel"])
    }

    @Test func passwordAndMountAlerts() {
        let volume = makeUnmountedDrive(encrypted: true).volumes[0]
        let (first, field) = BlockedAlert.passwordAlert(volume, error: nil)
        #expect(first.messageText == "Enter the password for “Photos”")
        #expect(first.informativeText == "The volume is encrypted. macOS locks it whenever it is unmounted.")
        #expect(first.accessoryView === field)
        #expect(field.placeholderString == "Password")
        #expect(first.buttons.map(\.title) == ["Mount", "Cancel"])
        #expect(first.buttons[1].keyEquivalent == "\u{1b}")
        let (again, _) = BlockedAlert.passwordAlert(volume, error: "Passphrase incorrect")
        #expect(again.informativeText == "That didn’t work: Passphrase incorrect")

        let failure = BlockedAlert.mountFailureAlert(volume, message: "Damaged")
        #expect(failure.messageText == "“Photos” couldn’t be mounted")
        #expect(failure.informativeText == "Damaged")
        #expect(BlockedAlert.mountFailureAlert(volume, message: nil).informativeText
                == "macOS reported an error. Try again in a moment.")
    }

    @Test func activityTexts() {
        #expect(DriveActivity.ejecting.text == "Ejecting…")
        #expect(DriveActivity.unmounting.text == "Unmounting…")
        #expect(DriveActivity.mounting.text == "Mounting…")
        #expect(Presentation.details(makeUnmountedDrive()) == "WD Elements · USB · Not mounted")
    }
}
