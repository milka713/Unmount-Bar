import AppKit
import ServiceManagement
import UnmountBarCore

/// The menu bar item and its menu. A real NSMenu, as the system's own items
/// use: macOS highlights the icon and places the menu under it, keeps the
/// menu bar shown over a full-screen app while the menu is open, closes the
/// menu when the user swipes to another space, and handles the keyboard.
/// Unmount Bar is an agent app (LSUIElement), so its menu opens over full-screen
/// apps too.
///
/// Each drive is a row with an eject button; ejecting keeps the menu open
/// and shows in the row, which then folds away. Each row has a submenu: the
/// processes using the drive, rescanned every two seconds while it is open
/// and never otherwise.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    /// How long the eject's end shows, and how the rows move.
    struct Timing {
        var ejectedHold: Duration = .milliseconds(900)
        /// How long an ejected device may take to leave. Past that, one
        /// still there stayed (many hard disk cases do): its row stays.
        var ejectedGrace: Duration = .seconds(4)
        var fold: Duration = .milliseconds(220)
        var unfold: Duration = .milliseconds(180)
    }

    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    private let monitor: any DriveSource
    private let coordinator: any EjectControl
    private let loginItem: any LoginItemControl
    private let scan: DriveMenu.Scan
    private let timing: Timing

    /// Submenus by drive id, kept while the drive's row is.
    private(set) var driveMenus: [String: DriveMenu] = [:]
    /// The drives' rows, in the menu's order.
    private(set) var rows: [String: RowItem<DriveRowView>] = [:]
    /// Rows on their way out: the check mark showing, or folding.
    private(set) var departing: Set<String> = []
    /// Drives just ejected, and when: their rows show the check mark while
    /// the device may still be leaving, whatever the monitor lists.
    private var ejected: [String: ContinuousClock.Instant] = [:]
    /// Ejected drives whose device stayed: shown stopped, greyed out, until
    /// mounted again or unplugged.
    private(set) var stopped: Set<String> = []
    private(set) var isOpen = false

    private let header = NSMenuItem.sectionHeader(title: "")
    let placeholder = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private(set) var ejectAll: ActionItem!
    let login = RowItem(SwitchRowView(""), title: "")
    private var about: ActionItem!
    /// Check for Updates: checks with the menu open, shows the result.
    private(set) var updateItem: RowItem<UpdateRowView>?
    private let updates: (any UpdateControl)?
    private var quit: ActionItem!
    /// Asks before ejecting every drive.
    private let confirmEjectAll: @MainActor ([Drive]) -> Bool

    init(monitor: any DriveSource, coordinator: any EjectControl, loginItem: any LoginItemControl = LoginItem(),
         scan: @escaping DriveMenu.Scan = DriveMenu.liveScan, timing: Timing = Timing(),
         confirmEjectAll: @escaping @MainActor ([Drive]) -> Bool = BlockedAlert.confirmEjectAll,
         updates: (any UpdateControl)? = nil) {
        self.monitor = monitor
        self.updates = updates
        self.coordinator = coordinator
        self.loginItem = loginItem
        self.scan = scan
        self.timing = timing
        self.confirmEjectAll = confirmEjectAll
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.button?.toolTip = "Unmount Bar"
        item.behavior = []

        placeholder.isEnabled = false
        ejectAll = ActionItem("", key: "e") { [weak self] in self?.ejectEverything() }
        ejectAll.image = NSImage(systemSymbolName: "eject", accessibilityDescription: nil)
        login.row.onToggle = { [loginItem, weak self] _ in
            loginItem.toggle()
            self?.login.row.isOn = loginItem.isEnabled
        }
        about = ActionItem("") {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.orderFrontStandardAboutPanel(nil)
        }
        quit = ActionItem("", key: "q") { NSApp.terminate(nil) }
        var fixed: [NSMenuItem] = [header, placeholder, .separator(), ejectAll, .separator(), login]
        if let updates {
            let row = UpdateRowView()
            row.action = { updates.menuClicked() }
            let item = RowItem(row, title: "")
            updateItem = item
            fixed.append(item)
            updates.onChange = { [weak self] in self?.showUpdates() }
        }
        menu.items = fixed + [about, quit]
        relabel()
        sync(animated: false)
    }

    /// The fixed items' titles, in the chosen language.
    func relabel() {
        header.title = String(localized: "External Disks", bundle: .app)
        placeholder.title = String(localized: "No external disks connected", bundle: .app)
        ejectAll.title = String(localized: "Eject All…", bundle: .app)
        login.title = String(localized: "Open at Login", bundle: .app)
        login.row.title.stringValue = login.title
        login.row.setAccessibilityLabel(login.title)
        about.title = String(localized: "About Unmount Bar", bundle: .app)
        quit.title = String(localized: "Quit Unmount Bar", bundle: .app)
        showUpdates()
    }

    /// The update row as the updater has it now; live while the menu is open.
    func showUpdates() {
        guard let updateItem, let updates else { return }
        updateItem.row.show(updates.menuItem)
        updateItem.title = updateItem.row.title.stringValue
    }

    /// Every drive, after the user agrees, one after another.
    func ejectEverything() {
        let drives = monitor.drives.filter { !departing.contains($0.id) && ejected[$0.id] == nil && !stopped.contains($0.id) }
        guard !drives.isEmpty else { return }
        close()
        guard confirmEjectAll(drives) else { return }
        coordinator.ejectAll(drives)
    }

    /// Takes the item out of the menu bar.
    func remove() {
        NSStatusBar.system.removeStatusItem(item)
    }

    /// Closes the menu, for an alert to take over.
    func close() {
        menu.cancelTracking()
    }

    /// The drives or an eject's progress changed.
    func refresh() {
        sync(animated: isOpen)
    }

    /// An eject finished: an ejected drive's row shows the check mark, then
    /// folds away.
    func finished(_ drive: Drive, _ outcome: FlowOutcome, action: DriveAction = .eject) {
        // An unmounted drive stays, its row showing it.
        guard action == .eject else { return }
        guard let row = rows[drive.id] else { return }
        if outcome == .ejected, departing.contains(drive.id) {
            // Unplugged while it was ejecting: the check mark, then away.
            guard isOpen else { removeRow(drive.id); return }
            row.row.showEjected()
            Task {
                try? await Task.sleep(for: timing.ejectedHold)
                await fold(drive.id)
            }
        } else if outcome == .ejected {
            // The check mark, until the device leaves (the row folds) or
            // the moment passes and it is still there (the row stays).
            ejected[drive.id] = .now
            row.row.showEjected()
            Task { [weak self, grace = timing.ejectedGrace] in
                try? await Task.sleep(for: grace)
                self?.settle(drive.id)
            }
            sync(animated: isOpen)
        } else if departing.contains(drive.id) {
            // Unplugged while it was ejecting, or menu closed: no check mark.
            Task { await fold(drive.id) }
        }
    }

    /// The moment after an eject has passed: a device still there stayed.
    private func settle(_ id: String) {
        guard ejected.removeValue(forKey: id) != nil else { return }
        guard let drive = monitor.drives.first(where: { $0.id == id }), let row = rows[id],
              !departing.contains(id) else { return }
        if !drive.isMounted { stopped.insert(id) }
        row.row.settle(drive: drive, stopped: stopped.contains(id))
        driveMenus[id]?.update(drive: drive, activity: coordinator.activity(id))
        sync(animated: isOpen)
    }

    private func updateIcon() {
        let state: MenuBarIcon.State = coordinator.isBusy ? .working : monitor.drives.isEmpty ? .empty : .connected
        item.button?.image = MenuBarIcon.image(state)
    }

    /// Puts the menu in step with the drives: new rows unfold, rows of
    /// drives gone fold away (or simply go while the menu is closed).
    private func sync(animated: Bool) {
        updateIcon()
        let drives = monitor.drives
        let ids = Set(drives.map(\.id))
        stopped.formIntersection(ids)

        for drive in drives where !departing.contains(drive.id) {
            // Mounted again, or being mounted (which spins the device up
            // even if it is then cancelled): no longer stopped.
            if drive.isMounted || coordinator.activity(drive.id) == .mounting { stopped.remove(drive.id) }
            if ejected[drive.id] != nil {
                // The check mark stays; the listing may be out of date.
                continue
            } else if let row = rows[drive.id] {
                row.row.update(drive: drive, activity: coordinator.activity(drive.id), stopped: stopped.contains(drive.id))
                driveMenus[drive.id]?.update(drive: drive, activity: coordinator.activity(drive.id))
            } else {
                add(drive, animated: animated)
            }
        }
        for id in rows.keys where !ids.contains(id) && !departing.contains(id) {
            if let at = ejected.removeValue(forKey: id) {
                // The device left: the check mark a little longer, then away.
                guard animated else { removeRow(id); continue }
                departing.insert(id)
                let rest = timing.ejectedHold - at.duration(to: .now)
                Task {
                    if rest > .zero { try? await Task.sleep(for: rest) }
                    await fold(id)
                }
            } else if !animated {
                removeRow(id)
            } else if coordinator.isEjecting(id) {
                // Gone before the eject reported: the check mark comes with
                // its result.
                departing.insert(id)
            } else {
                departing.insert(id)
                Task { await fold(id) }
            }
        }
        ejectAll.isEnabled = drives.contains { !departing.contains($0.id) && ejected[$0.id] == nil && !stopped.contains($0.id) }
        placeholder.isHidden = !rows.isEmpty
        login.row.isOn = loginItem.isEnabled
    }

    private func add(_ drive: Drive, animated: Bool) {
        let view = DriveRowView(drive: drive)
        view.update(drive: drive, activity: coordinator.activity(drive.id), stopped: stopped.contains(drive.id))
        let row = RowItem(view, title: drive.displayName)
        let sub = DriveMenu(drive: drive, coordinator: coordinator, scan: scan)
        driveMenus[drive.id] = sub
        row.submenu = sub.menu
        view.onEject = { [weak self, weak view] in
            guard let self, let view else { return }
            self.coordinator.eject(view.drive)
        }
        view.onMount = { [weak self, weak view] in
            guard let self, let view else { return }
            self.coordinator.mount(view.drive)
        }
        view.onUnmount = { [weak self, weak view] in
            guard let self, let view else { return }
            self.coordinator.unmount(view.drive)
        }
        view.onOpen = { [weak self, weak view] info in
            guard let self, let view else { return }
            // Finder comes forward: the menu closes for it.
            self.menu.cancelTracking()
            let paths = view.drive.mountPaths
            if info { Finder.showInfo(paths) } else { Finder.open(paths) }
        }
        // After the last row, in the monitor's order.
        let last = menu.items.lastIndex { $0 is RowItem<DriveRowView> } ?? menu.index(of: header)
        rows[drive.id] = row
        if animated {
            view.setFrameSize(NSSize(width: view.frame.width, height: 0))
            view.alphaValue = 0
        }
        menu.insertItem(row, at: last + 1)
        placeholder.isHidden = true
        if animated {
            Task { await view.animate(height: DriveRowView.height, alpha: 1, duration: timing.unfold) }
        }
    }

    /// Folds the row away and takes it out of the menu.
    private func fold(_ id: String) async {
        guard let row = rows[id] else { return }
        departing.insert(id)
        if isOpen { await row.row.animate(height: 0, alpha: 0, duration: timing.fold) }
        removeRow(id)
        // A drive that came back meanwhile gets its row again.
        sync(animated: isOpen)
    }

    private func removeRow(_ id: String) {
        guard let row = rows.removeValue(forKey: id) else { return }
        departing.remove(id)
        // Only its scanning stops: cancelling a submenu's tracking would
        // end all of the menu's, closing the open menu with it.
        driveMenus.removeValue(forKey: id)?.stop()
        row.submenu = nil
        if menu.index(of: row) >= 0 { menu.removeItem(row) }
        placeholder.isHidden = !rows.isEmpty
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Opening: rows on their way out have gone.
        for id in departing { removeRow(id) }
        relabel()
        sync(animated: false)
    }

    func menuWillOpen(_ menu: NSMenu) { isOpen = true }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
        updates?.menuClosed()
        for id in departing where !coordinator.isEjecting(id) { removeRow(id) }
        sync(animated: false)
    }

    static func signature(_ i: NSMenuItem) -> String {
        "\(i.isSeparatorItem)|\(i.title)|\(i.subtitleText)|\(i.isEnabled)|\(i.state.rawValue)|\(i.isSectionHeader)"
    }
}

/// The updates, as the menu sees them.
@MainActor
protocol UpdateControl: AnyObject {
    var menuItem: UpdateMenuItem { get }
    var onChange: (@MainActor () -> Void)? { get set }
    func menuClicked()
    func menuClosed()
}

extension Updater: UpdateControl {}

/// A drive's submenu.
@MainActor
final class DriveMenu: NSObject, NSMenuDelegate {
    /// Finds the processes using these mount points, off the main thread.
    typealias Scan = @Sendable ([String]) async -> [Blocker]
    static let liveScan: Scan = { await BlockerScanner.scanInBackground(mountPaths: $0) }

    let menu = NSMenu()
    private(set) var drive: Drive
    private let coordinator: any EjectControl
    private let scan: Scan
    private let interval: Duration
    private var activity: DriveActivity?
    /// The last scan, nil before the first one finishes.
    private(set) var blockers: [Blocker]?
    private var scanning: Task<Void, Never>?
    private(set) var isOpen = false

    init(drive: Drive, coordinator: any EjectControl, scan: @escaping Scan = DriveMenu.liveScan,
         interval: Duration = .seconds(2)) {
        self.drive = drive
        self.coordinator = coordinator
        self.scan = scan
        self.interval = interval
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    func update(drive: Drive, activity: DriveActivity?) {
        guard drive != self.drive || activity != self.activity else { return }
        self.drive = drive
        self.activity = activity
        if isOpen { rebuild() }
    }

    func close() {
        stop()
        trackingCancels += 1
        menu.cancelTracking()
    }

    /// How many times `close` ended the menus' tracking.
    private(set) var trackingCancels = 0

    /// Stops looking for the processes, leaving the menus as they are.
    func stop() {
        scanning?.cancel()
        scanning = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuild() }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        scanning?.cancel()
        scanning = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let paths = self.drive.mountPaths
                let found = paths.isEmpty ? [] : await self.scan(paths)
                guard !Task.isCancelled else { return }
                if found != self.blockers {
                    self.blockers = found
                    self.rebuild()
                }
                try? await Task.sleep(for: self.interval)
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        isOpen = false
        scanning?.cancel()
        scanning = nil
    }

    /// The rows that act without closing the menu, kept from one rebuild to
    /// the next: a row clicked stays the same object while its click is
    /// handled and after, and only its title, picture and state change.
    private var actionRows: [String: RowItem<ActionRowView>] = [:]
    private var volumeRows: [String: RowItem<VolumeRowView>] = [:]

    private func actionRow(_ key: String, _ title: String, image: NSImage, imageKey: String,
                           action: @escaping @MainActor (DriveMenu) -> Void) -> RowItem<ActionRowView> {
        let item = actionRows[key] ?? {
            let made = RowItem(ActionRowView(title, image: image, key: imageKey) { [weak self] in
                guard let self, self.activity == nil else { return }
                action(self)
            }, title: title)
            actionRows[key] = made
            return made
        }()
        item.title = title
        item.row.setTitle(title, image: image, key: imageKey)
        item.row.isEnabled = activity == nil
        return item
    }

    private func volumeRow(_ v: VolumeInfo) -> RowItem<VolumeRowView> {
        let item = volumeRows[v.id] ?? {
            let row = VolumeRowView(volume: v)
            row.onMount = { [weak self, weak row] in
                guard let self, let row, self.activity == nil else { return }
                self.coordinator.mount(row.volume, of: self.drive)
            }
            row.onUnmount = { [weak self, weak row] in
                guard let self, let row, self.activity == nil else { return }
                self.coordinator.unmount(row.volume, of: self.drive)
            }
            row.onShow = { [weak self, weak row] in
                guard let self, let path = row?.volume.mountPath else { return }
                // Finder comes forward: the menus close for it.
                self.menu.cancelTracking()
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            }
            let made = RowItem(row, title: v.name)
            volumeRows[v.id] = made
            return made
        }()
        item.title = v.name
        item.row.update(volume: v, enabled: activity == nil)
        return item
    }

    private func rebuild() {
        var items: [NSMenuItem] = []
        var keys: Set<String> = []
        func row(_ key: String, _ title: String, image: NSImage, imageKey: String, tip: String? = nil,
                 action: @escaping @MainActor (DriveMenu) -> Void) {
            keys.insert(key)
            let item = actionRow(key, title, image: image, imageKey: imageKey, action: action)
            item.row.toolTip = tip
            items.append(item)
        }
        let network = drive.kind == .network
        let name = drive.displayName
        if let activity {
            let busy = NSMenuItem(title: activity.text, action: nil, keyEquivalent: "")
            busy.isEnabled = false
            items.append(busy)
        }
        row("eject", network ? String(localized: "Disconnect “\(name)”", bundle: .app)
                             : String(localized: "Eject “\(name)”", bundle: .app),
            image: Symbols.eject, imageKey: "eject") {
            $0.coordinator.eject($0.drive)
        }
        // The whole disk: mount what isn't mounted, else unmount it all.
        if !network {
            if !drive.unmountedVolumes.isEmpty {
                row("toggle", String(localized: "Mount “\(name)”", bundle: .app), image: Symbols.mount, imageKey: "mount") {
                    $0.coordinator.mount($0.drive)
                }
            } else {
                row("toggle", String(localized: "Unmount “\(name)”", bundle: .app), image: Symbols.unmount, imageKey: "unmount",
                    tip: String(localized: "The disk stays connected and can be mounted again.", bundle: .app)) {
                    $0.coordinator.unmount($0.drive)
                }
            }
        }

        // Each volume with its own buttons, when there is more than one.
        var volumeKeys: Set<String> = []
        if drive.volumes.count > 1 {
            items.append(.separator())
            items.append(.sectionHeader(title: String(localized: "Volumes", bundle: .app)))
            for v in drive.volumes {
                volumeKeys.insert(v.id)
                items.append(volumeRow(v))
            }
        }
        for key in actionRows.keys where !keys.contains(key) { actionRows[key] = nil }
        for key in volumeRows.keys where !volumeKeys.contains(key) { volumeRows[key] = nil }

        guard drive.isMounted else {
            apply(items)
            return
        }
        items.append(.separator())
        items.append(.sectionHeader(title: String(localized: "In Use By", bundle: .app)))
        switch blockers {
        case nil:
            let checking = NSMenuItem(title: String(localized: "Checking…", bundle: .app), action: nil, keyEquivalent: "")
            checking.isEnabled = false
            items.append(checking)
        case let list? where list.isEmpty:
            let free = NSMenuItem(title: String(localized: "Nothing is using the disk", bundle: .app), action: nil, keyEquivalent: "")
            free.image = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: nil)
            free.isEnabled = false
            items.append(free)
        case let list?:
            for b in list {
                let look = Presentation.look(b, on: drive)
                let row = ActionItem(look.title) { [weak self] in
                    guard let self else { return }
                    self.coordinator.quit(b, title: look.title)
                }
                row.image = look.image
                row.setSubtitle(look.subtitle)
                row.isEnabled = look.canEnd && activity == nil
                row.toolTip = look.canEnd ? String(localized: "Click to quit", bundle: .app) : nil
                items.append(row)
            }
        }

        if drive.volumes.count == 1, let path = drive.volumes.first?.mountPath {
            items.append(.separator())
            items.append(ActionItem(String(localized: "Show in Finder", bundle: .app)) {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            })
        }

        apply(items)
    }

    /// Puts these items in the menu, changing only what differs: items kept
    /// stay where they are, so an open menu is not disturbed.
    private func apply(_ items: [NSMenuItem]) {
        let current = menu.items
        if current.count == items.count,
           zip(current, items).allSatisfy({ $0 === $1 || StatusMenu.signature($0) == StatusMenu.signature($1) && !($1 is RowItem<ActionRowView>) }) {
            return
        }
        let wanted = Set(items.map(ObjectIdentifier.init))
        for item in current where !wanted.contains(ObjectIdentifier(item)) { menu.removeItem(item) }
        for (i, item) in items.enumerated() {
            if i < menu.items.count, menu.items[i] === item { continue }
            if menu.index(of: item) >= 0 { menu.removeItem(item) }
            menu.insertItem(item, at: i)
        }
    }
}

/// A menu item that runs a closure.
@MainActor
final class ActionItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(_ title: String, key: String = "", action: @escaping @MainActor () -> Void) {
        run = action
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { run() }
}

extension NSMenuItem {
    /// The grey second line under the title (macOS 14.4 and later; on
    /// earlier versions the title carries it).
    func setSubtitle(_ text: String) {
        if #available(macOS 14.4, *) {
            subtitle = text.isEmpty ? nil : text
        } else if !text.isEmpty {
            let s = NSMutableAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)])
            s.append(NSAttributedString(string: "\n" + text, attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
            attributedTitle = s
        }
        representedObject = text
    }

    var subtitleText: String { representedObject as? String ?? "" }
}

/// Where the drives come from: the volume monitor.
@MainActor
protocol DriveSource: AnyObject {
    var drives: [Drive] { get }
}

extension VolumeMonitor: DriveSource {}

/// Ejects and quits started from the menu: the eject coordinator.
@MainActor
protocol EjectControl: AnyObject {
    var isBusy: Bool { get }
    func isEjecting(_ id: String) -> Bool
    /// What is being done to the drive now, if anything.
    func activity(_ id: String) -> DriveActivity?
    func eject(_ drive: Drive)
    /// Unmounts the drive's volumes and leaves it connected.
    func unmount(_ drive: Drive)
    /// Mounts one of its volumes again.
    func mount(_ volume: VolumeInfo, of drive: Drive)
    /// Mounts all of its volumes that are not mounted.
    func mount(_ drive: Drive)
    /// Unmounts one of its volumes.
    func unmount(_ volume: VolumeInfo, of drive: Drive)
    /// Ejects these drives one after another.
    func ejectAll(_ drives: [Drive])
    func quit(_ blocker: Blocker, title: String)
}

@MainActor
protocol LoginItemControl {
    var isEnabled: Bool { get }
    func toggle()
}

/// Open at Login, through the system's Login Items.
@MainActor
struct LoginItem: LoginItemControl {
    var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    func toggle() {
        do {
            if isEnabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}
