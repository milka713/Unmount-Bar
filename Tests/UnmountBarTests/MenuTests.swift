import AppKit
import Testing
@testable import UnmountBar
@testable import UnmountBarCore

@MainActor
@Suite("Status menu", .serialized)
struct StatusMenuTests {
    static let instant = StatusMenu.Timing(ejectedHold: .zero, ejectedGrace: .seconds(60), fold: .zero, unfold: .zero)

    func make(_ drives: [Drive] = [], control: FakeControl = FakeControl(), login: FakeLogin = FakeLogin(),
              scan: @escaping DriveMenu.Scan = { _ in [] },
              confirm: @escaping @MainActor ([Drive]) -> Bool = { _ in true }) -> (StatusMenu, FakeSource) {
        // A status item needs the app's connection to the window server,
        // which the shared application opens.
        _ = NSApplication.shared
        let source = FakeSource(drives)
        let menu = StatusMenu(monitor: source, coordinator: control, loginItem: login, scan: scan, timing: Self.instant,
                              confirmEjectAll: confirm)
        return (menu, source)
    }

    func icon(_ state: MenuBarIcon.State) -> Data? { MenuBarIcon.image(state).tiffRepresentation }

    func rowViews(_ s: StatusMenu) -> [DriveRowView] {
        s.menu.items.compactMap { ($0 as? RowItem<DriveRowView>)?.row }
    }

    @Test func emptyMenu() {
        let (status, _) = make()
        defer { status.remove() }
        #expect(status.item.button?.image?.tiffRepresentation == icon(.empty))
        #expect(status.item.button?.toolTip == "Unmount Bar")
        status.menu.open()
        #expect(status.menu.titles == ["External Disks", "No external disks connected", "—", "Eject All…", "—",
                                       "Open at Login", "About Unmount Bar", "Quit Unmount Bar"])
        #expect(status.menu.items[0].isSectionHeader)
        #expect(!status.placeholder.isHidden)
        #expect(!status.placeholder.isEnabled)
        #expect(status.ejectAll.isEnabled == false)
        #expect(status.ejectAll.keyEquivalent == "e")
        status.ejectEverything() // nothing to eject: no question
        #expect(status.menu.item(titled: "Quit Unmount Bar")?.keyEquivalent == "q")
        #expect(status.menu.item(titled: "About Unmount Bar")?.isEnabled == true)
        status.menu.close()
    }

    @Test func drivesAndEjectAll() {
        let control = FakeControl()
        let a = makeDrive(id: "disk4", name: "Photos"), b = makeDrive(id: "disk6", name: "Backup")
        let (status, _) = make([a, b], control: control)
        defer { status.remove() }
        #expect(status.item.button?.image?.tiffRepresentation == icon(.connected))
        status.menu.open()
        #expect(status.menu.titles.prefix(4) == ["External Disks", "Photos", "Backup", "No external disks connected"])
        #expect(status.placeholder.isHidden)
        let rows = rowViews(status)
        #expect(rows.map(\.title.stringValue) == ["Photos", "Backup"])
        #expect(rows[0].subtitle.stringValue == Presentation.details(a))
        #expect(rows[0].icon.image != nil)
        #expect(rows[0].state == .idle)
        #expect(status.rows["disk4"]?.submenu === status.driveMenus["disk4"]?.menu)
        status.menu.click("Eject All…")
        #expect(control.ejectedAll == [["disk4", "disk6"]])
    }

    @Test func ejectAllAsksFirst() {
        let control = FakeControl()
        final class Answers { var asked: [[String]] = []; var answer = false }
        let a = Answers()
        let (status, _) = make([makeDrive(id: "disk4"), makeDrive(id: "disk6", name: "Backup")], control: control,
                               confirm: { a.asked.append($0.map(\.id)); return a.answer })
        defer { status.remove() }
        status.menu.open()
        status.ejectEverything()
        #expect(a.asked == [["disk4", "disk6"]])
        #expect(control.ejectedAll.isEmpty, "cancelled")
        a.answer = true
        status.ejectEverything()
        #expect(control.ejectedAll == [["disk4", "disk6"]])
    }

    @Test func titlesFollowTheLanguage() {
        let (status, _) = make([makeDrive()])
        defer { status.remove() }
        let saved = Language.current
        Language.use(defaults: .standard, resources: testResources)
        // Synchronous on the main actor: no other test sees Russian.
        Language.current = .russian
        status.relabel()
        #expect(status.menu.titles.first == "Внешние диски")
        #expect(status.ejectAll.title == "Извлечь все…")
        #expect(status.login.row.title.stringValue == "Открывать при входе")
        Language.current = .english
        status.relabel()
        #expect(status.menu.titles.first == "External Disks")
        Language.current = saved
    }

    @Test func ejectButtonInTheRow() {
        let control = FakeControl()
        let (status, _) = make([makeDrive()], control: control)
        defer { status.remove() }
        status.menu.open()
        let row = rowViews(status)[0]
        row.layoutSubtreeIfNeeded()
        row.click(at: NSPoint(x: 40, y: 20)) // on the name: the submenu's, not an eject
        #expect(control.ejected.isEmpty)
        row.click(at: NSPoint(x: row.ejectArea.midX, y: 20))
        #expect(control.ejected == ["disk4"])
        #expect(row.accessibilityPerformPress())
        #expect(control.ejected == ["disk4", "disk4"])
    }

    @Test func ejectingShowsProgress() {
        let control = FakeControl()
        control.ejectingIDs = ["disk4"]
        let (status, _) = make([makeDrive()], control: control)
        defer { status.remove() }
        #expect(status.item.button?.image?.tiffRepresentation == icon(.working))
        status.menu.open()
        let row = rowViews(status)[0]
        #expect(row.state == .ejecting)
        #expect(row.subtitle.stringValue == "Ejecting…")
        #expect(row.ejectButton.isHidden)
        // No second eject from the row while one runs.
        row.layoutSubtreeIfNeeded()
        row.click(at: NSPoint(x: row.ejectArea.midX, y: 20))
        #expect(control.ejected.isEmpty)
    }

    @Test func unmountedDriveKeepsItsRow() {
        let (status, source) = make([makeDrive()])
        defer { status.remove() }
        status.menu.open()
        status.finished(makeDrive(), .ejected, action: .unmount)
        source.drives = [makeUnmountedDrive()]
        status.refresh()
        let row = status.rows["disk4"]?.row
        #expect(row?.state == .idle, "no “Ejected” for an unmount")
        #expect(row?.subtitle.stringValue == "Eject before unplugging")
        status.menu.close()
    }

    final class FakeUpdates: UpdateControl {
        var menuItem: UpdateMenuItem = .check { didSet { onChange?() } }
        var onChange: (@MainActor () -> Void)?
        var clicks = 0
        var closes = 0
        func menuClicked() { clicks += 1 }
        func menuClosed() { closes += 1 }
    }

    @Test func updateItem() {
        _ = NSApplication.shared
        let updates = FakeUpdates()
        let status = StatusMenu(monitor: FakeSource(), coordinator: FakeControl(), loginItem: FakeLogin(),
                                scan: { _ in [] }, timing: Self.instant, confirmEjectAll: { _ in true }, updates: updates)
        defer { status.remove() }
        status.menu.open()
        #expect(status.menu.titles.suffix(4) == ["Open at Login", "Check for Updates…", "About Unmount Bar", "Quit Unmount Bar"])
        // A row of its own: clicking it keeps the menu open.
        status.updateItem?.row.click(at: .zero)
        #expect(updates.clicks == 1)
        // It follows the updater while the menu is open.
        for (item, title) in [(UpdateMenuItem.checking, "Checking for Updates…"),
                              (.upToDate, "Unmount Bar is up to date"),
                              (.checkFailed("No network"), "Couldn’t check for updates"),
                              (.update("0.3.0"), "0.3.0 is available"),
                              (.updating("0.3.0"), "Updating to 0.3.0…"), (.check, "Check for Updates…")] {
            updates.menuItem = item
            #expect(status.updateItem?.title == title)
            #expect(status.updateItem?.row.title.stringValue == title)
        }
        updates.menuItem = .update("0.3.0")
        #expect(status.updateItem?.row.updateButton.isHidden == false, "a small button in the accent colour")
        #expect(status.updateItem?.row.icon.contentTintColor == .controlAccentColor)
        status.updateItem?.row.click(at: .zero)
        #expect(updates.clicks == 2, "it opens the offer")
        updates.menuItem = .checking
        #expect(status.updateItem?.row.updateButton.isHidden == true)
        #expect(status.updateItem?.row.isEnabled == false, "nothing to click while checking")
        updates.menuItem = .checkFailed("No network")
        #expect(status.updateItem?.row.toolTip == "No network")
        updates.menuItem = .check
        status.menu.close()
        #expect(updates.closes == 1, "the result is reset when the menu closes")
        // Without an update source, no item at all.
        let (plain, _) = make()
        defer { plain.remove() }
        #expect(plain.updateItem == nil)
    }

    @Test func loginSwitch() {
        let login = FakeLogin()
        let (status, _) = make(login: login)
        defer { status.remove() }
        status.menu.open()
        #expect(!status.login.row.isOn)
        status.login.row.click(at: .zero)
        #expect(login.toggles == 1)
        #expect(status.login.row.isOn)
        #expect(status.login.row.accessibilityValue() as? Bool == true)
        #expect(status.login.row.accessibilityRole() == .checkBox)
    }

    @Test func ejectedRowShowsCheckAndFolds() async {
        let control = FakeControl()
        let drive = makeDrive()
        let (status, source) = make([drive], control: control)
        defer { status.remove() }
        status.menu.open()
        let row = rowViews(status)[0]
        let submenu = status.driveMenus["disk4"]

        status.finished(drive, .ejected)
        #expect(row.state == .ejected)
        #expect(row.subtitle.stringValue == "Ejected — you can unplug it")
        // The monitor still lists it for a moment: the check mark stays.
        status.refresh()
        #expect(row.state == .ejected)
        #expect(status.ejectAll.isEnabled == false)
        // The device leaves: the row folds away.
        source.drives = []
        status.refresh()
        #expect(status.departing == ["disk4"])
        #expect(await until { status.rows.isEmpty })
        #expect(!status.placeholder.isHidden)
        #expect(status.ejectAll.isEnabled == false)
        // Folding the row never ends the menu's tracking: the menu stays open.
        #expect(submenu?.trackingCancels == 0)
        #expect(status.isOpen)

        // Plugged in again: a new row.
        source.drives = [drive]
        status.refresh()
        #expect(status.rows["disk4"] != nil)
        #expect(await until { status.rows["disk4"]?.row.frame.height == DriveRowView.height })
        #expect(status.rows["disk4"]?.row.alphaValue == 1)
    }

    /// Many hard disk cases stay connected after an eject: the row stays,
    /// greyed out and marked safe to unplug, until mounted again or gone.
    @Test func driveThatStaysAfterEjectStaysInTheList() async {
        let drive = makeDrive()
        let source = FakeSource()
        source.drives = [drive]
        let control = FakeControl()
        let status = StatusMenu(monitor: source, coordinator: control, loginItem: FakeLogin(), scan: { _ in [] },
                                timing: .init(ejectedHold: .zero, ejectedGrace: .milliseconds(150), fold: .zero, unfold: .zero),
                                confirmEjectAll: { _ in true })
        defer { status.remove() }
        status.menu.open()
        defer { status.menu.close() }
        let row = try! #require(status.rows["disk4"]).row
        status.finished(drive, .ejected)
        source.drives = [makeUnmountedDrive()]
        status.refresh()
        #expect(row.state == .ejected, "the check mark while the device may be leaving")
        #expect(await until { status.stopped == ["disk4"] }, "still there: stopped")
        #expect(status.rows["disk4"]?.row === row, "never gone from the list")
        #expect(row.state == .idle)
        #expect(row.isStopped)
        #expect(row.isDimmed)
        #expect(row.subtitle.stringValue == "Stopped — safe to unplug")
        #expect(row.canMount, "it can be mounted again")
        #expect(row.mountButton.toolTip == "Mount (wakes the disk up)")
        // The eject button's place: a green check that only says so.
        #expect(!row.canEject)
        #expect(row.ejectButton.image?.accessibilityDescription == "Stopped — safe to unplug")
        #expect(row.ejectButton.contentTintColor == .systemGreen)
        row.layoutSubtreeIfNeeded()
        row.click(at: NSPoint(x: row.ejectArea.midX, y: 20))
        #expect(control.ejected.isEmpty, "no eject from the check mark")
        #expect(row.accessibilityPerformPress(), "VoiceOver's press mounts it")
        #expect(control.mountedDrives == ["disk4"])
        #expect(status.ejectAll.isEnabled == false, "nothing left to eject")
        status.refresh()
        #expect(row.isStopped, "stays stopped")
        // A mount tried and cancelled (its password asked, not given):
        // the device spun up, so it is no longer shown as stopped.
        control.activities["disk4"] = .mounting
        status.refresh()
        control.activities["disk4"] = nil
        status.refresh()
        #expect(status.stopped.isEmpty)
        #expect(!row.isStopped)
        #expect(row.subtitle.stringValue == "Eject before unplugging")
        #expect(row.canEject, "it can be stopped again")
        #expect(row.ejectButton.image?.accessibilityDescription == "Eject")
        #expect(row.isDimmed)
        // Ejected again: stopped again.
        status.finished(drive, .ejected)
        #expect(await until { status.stopped == ["disk4"] })
        // Mounted again (from the row or Disk Utility): as any mounted drive.
        source.drives = [drive]
        status.refresh()
        #expect(status.stopped.isEmpty)
        #expect(!row.isStopped)
        #expect(!row.isDimmed)
        #expect(row.subtitle.stringValue == "WD Elements · USB · 1 TB free of 2 TB")
        #expect(row.mountButton.isHidden, "mounted: one button, eject")
        #expect(status.ejectAll.isEnabled)
    }

    @Test func driveUnpluggedWhileEjectingShowsTheCheckMark() async {
        let drive = makeDrive()
        let control = FakeControl()
        let (status, source) = make([drive], control: control)
        defer { status.remove() }
        status.menu.open()
        defer { status.menu.close() }
        control.activities["disk4"] = .ejecting
        source.drives = []
        status.refresh()
        #expect(status.departing == ["disk4"])
        control.activities["disk4"] = nil
        status.finished(drive, .ejected)
        #expect(status.rows["disk4"]?.row.state == .ejected)
        #expect(await until { status.rows.isEmpty })
    }

    @Test func unpluggedRowFolds() async {
        let (status, source) = make([makeDrive()])
        defer { status.remove() }
        status.menu.open()
        source.drives = []
        status.refresh()
        #expect(await until { status.rows.isEmpty })
        #expect(status.driveMenus.isEmpty)
        #expect(status.item.button?.image?.tiffRepresentation == icon(.empty))
    }

    @Test func goneWhileEjectingWaitsForTheResult() async {
        let control = FakeControl()
        let drive = makeDrive()
        let (status, source) = make([drive], control: control)
        defer { status.remove() }
        status.menu.open()
        control.ejectingIDs = ["disk4"]
        status.refresh()
        source.drives = []
        status.refresh()
        #expect(status.departing == ["disk4"])
        try? await Task.sleep(for: .milliseconds(50))
        #expect(status.rows["disk4"] != nil, "kept until the eject reports")
        control.ejectingIDs = []
        status.finished(drive, .ejected)
        #expect(status.rows["disk4"]?.row.state == .ejected)
        #expect(await until { status.rows.isEmpty })
    }

    @Test func failedEjectKeepsTheRow() async {
        let control = FakeControl()
        let drive = makeDrive()
        let (status, _) = make([drive], control: control)
        defer { status.remove() }
        status.menu.open()
        control.ejectingIDs = ["disk4"]
        status.refresh()
        control.ejectingIDs = []
        status.finished(drive, .failed(message: "x"))
        status.refresh()
        #expect(status.rows["disk4"]?.row.state == .idle)
        #expect(status.departing.isEmpty)

        // Unplugged while ejecting, then cancelled: folds without a check mark.
        let (other, source) = make([drive], control: control)
        defer { other.remove() }
        other.menu.open()
        control.ejectingIDs = ["disk4"]
        other.refresh()
        source.drives = []
        other.refresh()
        control.ejectingIDs = []
        other.finished(drive, .cancelled)
        #expect(await until { other.rows.isEmpty })
    }

    @Test func closedMenuChangesWithoutAnimation() {
        let drive = makeDrive()
        let (status, source) = make([drive])
        defer { status.remove() }
        // Ejected while closed, and gone: no row when it next opens.
        status.finished(drive, .ejected)
        source.drives = []
        status.refresh()
        status.menu.open()
        #expect(status.rows.isEmpty)
        status.menu.close()
        source.drives = [drive]
        status.refresh()
        #expect(status.rows["disk4"]?.row.frame.height == DriveRowView.height)
        source.drives = []
        status.refresh()
        #expect(status.rows.isEmpty)
        #expect(status.menu.titles[1] == "No external disks connected")
        // A finished eject for a drive with no row changes nothing.
        status.finished(drive, .failed(message: nil))
        #expect(status.rows.isEmpty)
    }

    @Test func closingOrOpeningDropsDepartingRows() {
        let control = FakeControl()
        let drive = makeDrive()
        let (status, source) = make([drive], control: control)
        defer { status.remove() }
        status.menu.open()
        control.ejectingIDs = ["disk4"]
        status.refresh()
        source.drives = []
        status.refresh()
        #expect(status.departing == ["disk4"])
        status.menu.close()
        #expect(status.rows["disk4"] != nil, "still ejecting")
        control.ejectingIDs = []
        status.menu.open()
        #expect(status.rows.isEmpty)
        #expect(status.departing.isEmpty)
        status.close()
    }

    @Test func rowFollowsTheDrive() {
        let control = FakeControl()
        let (status, source) = make([makeDrive()], control: control)
        defer { status.remove() }
        status.menu.open()
        let row = status.rows["disk4"]
        source.drives = [makeDrive(name: "Renamed")]
        status.refresh()
        #expect(status.rows["disk4"] === row, "the same row, updated")
        #expect(row?.row.title.stringValue == "Renamed")
        #expect(status.driveMenus["disk4"]?.drive.displayName == "Renamed")
        #expect(row?.submenu === status.driveMenus["disk4"]?.menu)
    }
}

@MainActor
@Suite("Menu rows")
struct MenuRowTests {
    @Test func driveRowStates() {
        let row = DriveRowView(drive: makeDrive(kind: .network))
        #expect(row.frame.height == DriveRowView.height)
        #expect(row.accessibilityLabel() == "Photos")
        #expect(row.accessibilityRole() == .menuItem)
        #expect(row.isAccessibilityElement())
        row.update(drive: row.drive, activity: .ejecting)
        #expect(row.spinner.isHidden == false)
        row.showEjected()
        #expect(row.subtitle.stringValue == "Disconnected")
        #expect(row.ejectButton.contentTintColor == .systemGreen)
        row.update(drive: row.drive, activity: nil)
        #expect(row.state == .ejected, "the end is final")
        row.showEjected()
        #expect(row.state == .ejected)
    }

    @Test func rowsResizeInTheirMenu() async {
        let menu = NSMenu()
        let item = RowItem(ActionRowView("Go", symbol: "eject.fill") {}, title: "Go")
        menu.addItem(item)
        await item.row.animate(height: 10, alpha: 0.5, duration: .milliseconds(50))
        #expect(item.row.frame.height == 10)
        #expect(abs(item.row.alphaValue - 0.5) < 0.01)
        item.row.setHeight(10) // unchanged
        #expect(item.row.hitTest(NSPoint(x: 5, y: 5)) === item.row)
        #expect(item.row.hitTest(NSPoint(x: 5, y: 50)) == nil)
    }

    @Test func actionRow() {
        var runs = 0
        let row = ActionRowView("Eject “Photos”", symbol: "eject.fill") { runs += 1 }
        #expect(row.title.stringValue == "Eject “Photos”")
        #expect(row.icon.image != nil)
        row.click(at: .zero)
        #expect(runs == 1)
        #expect(row.accessibilityPerformPress())
        #expect(runs == 2)
        row.isEnabled = false
        #expect(!row.accessibilityPerformPress())
        #expect(runs == 2)
        #expect(row.textColor == .disabledControlTextColor)
        #expect(row.secondaryTextColor == .secondaryLabelColor)
        #expect(!row.isHighlighted)
    }
}

@MainActor
@Suite("Drive menu", .serialized)
struct DriveMenuTests {
    @Test func beforeTheFirstScan() {
        let control = FakeControl()
        let menu = DriveMenu(drive: makeDrive(), coordinator: control, scan: { _ in [] })
        menu.menu.delegate?.menuNeedsUpdate?(menu.menu)
        #expect(menu.menu.titles == ["Eject “Photos”", "Unmount “Photos”", "—", "In Use By", "Checking…", "—", "Show in Finder"])
        #expect(menu.menu.item(titled: "Checking…")?.isEnabled == false)
        let eject = menu.menu.items.first as? RowItem<ActionRowView>
        eject?.row.click(at: .zero) // the menu stays open
        #expect(control.ejected == ["disk4"])
    }

    @Test func networkDriveIsDisconnected() {
        let menu = DriveMenu(drive: makeDrive(kind: .network), coordinator: FakeControl(), scan: { _ in [] })
        menu.menu.delegate?.menuNeedsUpdate?(menu.menu)
        #expect(menu.menu.titles.first == "Disconnect “Photos”")
    }

    @Test func severalVolumes() {
        let menu = DriveMenu(drive: makeDrive(volumes: 2), coordinator: FakeControl(), scan: { _ in [] })
        menu.menu.delegate?.menuNeedsUpdate?(menu.menu)
        #expect(menu.menu.titles == ["Eject “Photos, Photos 2”", "Unmount “Photos, Photos 2”", "—", "Volumes", "Photos", "Photos 2", "—", "In Use By", "Checking…"])
        let row = (menu.menu.item(titled: "Photos 2") as? RowItem<VolumeRowView>)?.row
        #expect(row?.subtitle.stringValue == Presentation.capacity(total: 2_000_000_000_000, available: 1_000_000_000_000))
    }

    @Test func liveScanWhileOpen() async {
        let control = FakeControl()
        let pids = unusedPIDs(2)
        let script = ScanScript([[], [makeBlocker(pids[0], "vlc", writing: true), makeBlocker(pids[1], "Finder")]])
        let menu = DriveMenu(drive: makeDrive(), coordinator: control, scan: { script.next($0, nil) },
                             interval: .milliseconds(20))
        menu.menu.open()
        #expect(menu.isOpen)
        #expect(await until { menu.blockers == [] })
        #expect(menu.menu.item(titled: "Nothing is using the disk")?.isEnabled == false)
        #expect(await until { menu.blockers?.count == 2 })
        #expect(script.calls.first?.paths == ["/Volumes/Photos"])

        let vlc = menu.menu.item(titled: "vlc")
        #expect(vlc?.isEnabled == true)
        #expect(vlc?.toolTip == "Click to quit")
        #expect(vlc?.subtitleText.contains("a.mov") == true)
        let finder = menu.menu.items.first { $0.title == Presentation.look(makeBlocker(pids[1], "Finder"), on: nil).title }
        #expect(finder?.isEnabled == false)
        #expect(finder?.toolTip == nil)
        menu.menu.click("vlc")
        #expect(control.quits.map(\.0) == [pids[0]])

        // While ejecting, nothing can be clicked.
        menu.update(drive: menu.drive, activity: .ejecting)
        #expect(menu.menu.titles.first == "Ejecting…")
        #expect(menu.menu.item(titled: "vlc")?.isEnabled == false)

        menu.menu.close()
        #expect(!menu.isOpen)
        let calls = script.calls.count
        try? await Task.sleep(for: .milliseconds(100))
        #expect(script.calls.count == calls, "no scans while closed")
    }

    @Test func updateWhileClosedAndClose() async {
        let script = ScanScript([[]])
        let menu = DriveMenu(drive: makeDrive(), coordinator: FakeControl(), scan: { script.next($0, nil) },
                             interval: .milliseconds(20))
        menu.update(drive: makeDrive(name: "Renamed"), activity: nil)
        #expect(menu.drive.displayName == "Renamed")
        #expect(menu.menu.items.isEmpty, "built only when opened")
        menu.update(drive: menu.drive, activity: nil) // no change
        menu.menu.open()
        #expect(await until { menu.blockers != nil })
        menu.close()
        let calls = script.calls.count
        try? await Task.sleep(for: .milliseconds(100))
        #expect(script.calls.count == calls)
    }
}
