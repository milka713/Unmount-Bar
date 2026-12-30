import AppKit
import UnmountBarCore

/// A menu row Unmount Bar lays out itself, for rows that act without closing
/// the menu: a click on a view in a menu reaches the view, and the menu
/// stays open. It draws the system's selection when the pointer is over it,
/// and can grow or shrink while the menu is open.
@MainActor
class MenuRowView: NSView {
    /// Runs on a click anywhere in the row, if set and enabled.
    var action: (@MainActor () -> Void)?
    var isEnabled = true { didSet { needsDisplay = true } }
    /// Leading inset of a row's content, as the system's items have it.
    static let inset: CGFloat = 14
    static let width: CGFloat = 300
    /// From one icon button's centre to the next, as a pair of toolbar
    /// buttons sit: close, but each still easy to hit.
    static let buttonSpacing: CGFloat = 24

    private let selection = NSVisualEffectView()
    private(set) var isHighlighted = false

    init(height: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: height))
        autoresizingMask = [.width]
        clipsToBounds = true
        selection.material = .selection
        selection.state = .active
        selection.isEmphasized = true
        selection.blendingMode = .behindWindow
        selection.wantsLayer = true
        // The system's selection: inset from the menu's edges, rounded.
        if #available(macOS 26, *) {
            selection.layer?.cornerRadius = 8
            selection.frame = bounds.insetBy(dx: 6, dy: 0)
        } else {
            selection.layer?.cornerRadius = 4
            selection.frame = bounds.insetBy(dx: 5, dy: 0)
        }
        selection.autoresizingMask = [.width, .height]
        selection.isHidden = true
        addSubview(selection)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewWillDraw() {
        super.viewWillDraw()
        let on = enclosingMenuItem?.isHighlighted == true && isEnabled
        guard on != isHighlighted else { return }
        isHighlighted = on
        selection.isHidden = !on
        highlightChanged()
    }

    /// Recolours the content for the selection; subclasses override.
    func highlightChanged() {}

    var textColor: NSColor { isHighlighted ? .selectedMenuItemTextColor : (isEnabled ? .labelColor : .disabledControlTextColor) }
    var secondaryTextColor: NSColor { isHighlighted ? .selectedMenuItemTextColor.withAlphaComponent(0.85) : .secondaryLabelColor }

    /// The row takes every click in it, on its labels and icons too.
    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    /// The row keeps the press to itself: given to the menu, a press on an
    /// item with a submenu closes that submenu.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        click(at: convert(event.locationInWindow, from: nil))
    }

    /// A click in the row at this point.
    func click(at point: NSPoint) { action?() }

    override func accessibilityRole() -> NSAccessibility.Role? { .menuItem }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        click(at: NSPoint(x: bounds.maxX - 1, y: bounds.midY))
        return true
    }

    /// Grows or shrinks the row in the open menu, the menu with it, and
    /// fades it to `alpha`.
    func animate(height: CGFloat, alpha: CGFloat, duration: Duration) async {
        let startHeight = frame.height, startAlpha = alphaValue
        let frames = max(1, Int(duration / .milliseconds(16)))
        for i in 1...frames {
            // Ease in and out.
            let t = CGFloat(i) / CGFloat(frames), e = t * t * (3 - 2 * t)
            setHeight(startHeight + (height - startHeight) * e)
            alphaValue = startAlpha + (alpha - startAlpha) * e
            if i < frames { try? await Task.sleep(for: .milliseconds(16)) }
        }
    }

    func setHeight(_ height: CGFloat) {
        guard frame.height != height else { return }
        setFrameSize(NSSize(width: frame.width, height: height))
        if let item = enclosingMenuItem { item.menu?.itemChanged(item) }
    }

    static func label(_ font: NSFont) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = font
        l.lineBreakMode = .byTruncatingTail
        l.translatesAutoresizingMaskIntoConstraints = false
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }
}

/// A drive in the menu: its icon, name and space, an eject button at the
/// end as in Finder's sidebar, and an arrow to its submenu. Ejecting shows
/// in place: a spinner, then a check mark, and the row folds away.
///
/// The row always answers the user's question, "can I unplug it now?":
/// - mounted: its space, and the eject button;
/// - not mounted, the device running: "eject before unplugging", with the
///   eject button and a mount button;
/// - stopped (ejected, the device stayed): "safe to unplug", a green check
///   where the eject button was, and a mount button, which wakes it.
/// Unmounting without ejecting is in the submenu, not the row: it is
/// rarely what the user wants, and two eject-like buttons side by side
/// were the confusing part.
@MainActor
final class DriveRowView: MenuRowView {
    enum State: Equatable {
        case idle
        case ejecting
        case ejected
    }

    static let height: CGFloat = 40

    private(set) var drive: Drive
    private(set) var state: State = .idle
    /// What the row says while the drive is busy.
    private(set) var activity: DriveActivity = .ejecting
    var onEject: (@MainActor () -> Void)?
    /// Mounts the drive's volumes that are not mounted.
    var onMount: (@MainActor () -> Void)?
    /// A click on the rest of the row: opens the drive in Finder, or with
    /// Option held (true) shows its Get Info window.
    var onOpen: (@MainActor (_ info: Bool) -> Void)?
    /// Whether Option is held; a test sets it.
    var optionHeld: @MainActor () -> Bool = { NSEvent.modifierFlags.contains(.option) }

    let icon = NSImageView()
    let title = MenuRowView.label(.menuFont(ofSize: 0))
    let subtitle = MenuRowView.label(.menuFont(ofSize: NSFont.smallSystemFontSize))
    /// The eject button; for a stopped drive, a green check in its place.
    let ejectButton = NSImageView()
    /// Before the eject button: mount, once some volume isn't mounted.
    let mountButton = NSImageView()
    /// After the name: the drive has an encrypted volume.
    let lockBadge = NSImageView()
    let spinner = NSProgressIndicator()
    private let chevron = NSImageView()

    init(drive: Drive) {
        self.drive = drive
        super.init(height: Self.height)
        setAccessibilityLabel(drive.displayName)

        icon.translatesAutoresizingMaskIntoConstraints = false
        ejectButton.translatesAutoresizingMaskIntoConstraints = false
        ejectButton.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        mountButton.translatesAutoresizingMaskIntoConstraints = false
        lockBadge.translatesAutoresizingMaskIntoConstraints = false
        lockBadge.image = Symbols.lock
        lockBadge.toolTip = String(localized: "Encrypted", bundle: .app)
        lockBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        chevron.translatesAutoresizingMaskIntoConstraints = false

        let name = NSStackView(views: [title, lockBadge])
        name.orientation = .horizontal
        name.spacing = 4
        name.alignment = .centerY
        let text = NSStackView(views: [name, subtitle])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.translatesAutoresizingMaskIntoConstraints = false
        for v in [icon, text, mountButton, ejectButton, spinner, chevron] as [NSView] { addSubview(v) }

        // Pinned to the top, so the row folds from the bottom.
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            icon.centerYAnchor.constraint(equalTo: topAnchor, constant: Self.height / 2),
            icon.widthAnchor.constraint(equalToConstant: 26),
            icon.heightAnchor.constraint(equalToConstant: 26),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            text.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: mountButton.leadingAnchor, constant: -8),
            mountButton.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            mountButton.centerXAnchor.constraint(equalTo: ejectButton.centerXAnchor, constant: -Self.buttonSpacing),
            mountButton.widthAnchor.constraint(equalToConstant: 20),
            mountButton.heightAnchor.constraint(equalToConstant: 20),
            ejectButton.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            ejectButton.centerXAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -20),
            ejectButton.widthAnchor.constraint(equalToConstant: 20),
            ejectButton.heightAnchor.constraint(equalToConstant: 20),
            spinner.centerXAnchor.constraint(equalTo: ejectButton.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: ejectButton.centerYAnchor),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            chevron.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
        ])
        show()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Ejected, yet the device stayed connected (many hard disk cases do):
    /// stopped, safe to unplug, and shown greyed out until it is mounted.
    private(set) var isStopped = false

    /// The drive as it is now, and what is being done to it.
    func update(drive: Drive, activity: DriveActivity?, stopped: Bool = false) {
        guard state != .ejected else { return }
        let newState: State = activity == nil ? .idle : .ejecting
        guard drive != self.drive || newState != state || stopped != isStopped
              || (activity != nil && activity != self.activity) else { return }
        self.drive = drive
        if let activity { self.activity = activity }
        state = newState
        isStopped = stopped
        show()
    }

    /// After the check mark: the device is still there. The row stays, as
    /// the drive is now.
    func settle(drive: Drive, stopped: Bool) {
        state = .idle
        self.drive = drive
        isStopped = stopped
        ejectButton.image = Symbols.eject
        show()
    }

    /// The eject is done: the check mark, with the system's symbol animation.
    func showEjected() {
        guard state != .ejected else { return }
        state = .ejected
        show()
        let check = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: String(localized: "Ejected", bundle: .app))!
        ejectButton.setSymbolImage(check, contentTransition: .replace.downUp)
        ejectButton.addSymbolEffect(.bounce, options: .nonRepeating)
    }

    private func show() {
        title.stringValue = drive.displayName
        switch state {
        case .idle:
            subtitle.stringValue = isStopped ? String(localized: "Stopped — safe to unplug", bundle: .app)
                : mustEjectFirst ? String(localized: "Eject before unplugging", bundle: .app)
                : Presentation.details(drive)
            ejectButton.isHidden = false
            ejectButton.image = isStopped ? Symbols.stopped : Symbols.eject
            spinner.stopAnimation(nil)
        case .ejecting:
            subtitle.stringValue = activity.text
            ejectButton.isHidden = true
            spinner.startAnimation(nil)
        case .ejected:
            subtitle.stringValue = drive.kind == .network ? String(localized: "Disconnected", bundle: .app)
                                                          : String(localized: "Ejected — you can unplug it", bundle: .app)
            ejectButton.isHidden = false
            spinner.stopAnimation(nil)
        }
        ejectButton.toolTip = isStopped && state == .idle ? String(localized: "Stopped — safe to unplug", bundle: .app)
            : drive.kind == .network ? String(localized: "Disconnect", bundle: .app)
            : String(localized: "Eject — stops the disk so it can be unplugged", bundle: .app)
        mountButton.isHidden = !canMount
        mountButton.image = Symbols.mount
        mountButton.toolTip = isStopped ? String(localized: "Mount (wakes the disk up)", bundle: .app)
                                        : String(localized: "Mount", bundle: .app)
        lockBadge.isHidden = !drive.volumes.contains(where: \.isEncrypted)
        icon.image = Presentation.driveImage(drive, busy: state == .ejecting)
        // Not mounted: shown dimmer, as Finder shows an unavailable item.
        icon.alphaValue = isDimmed ? 0.45 : 1
        highlightChanged()
    }

    /// Nothing mounted, yet the device runs: unplugging it now would cut it
    /// off while running. Not said of a disk image, which has no device.
    var mustEjectFirst: Bool {
        !isStopped && !drive.isMounted && !drive.volumes.isEmpty && drive.kind != .network && drive.kind != .diskImage
    }

    /// Not mounted: the name greyed out, as Finder greys what isn't there.
    var isDimmed: Bool { !drive.isMounted && !drive.volumes.isEmpty && state != .ejected }

    override func highlightChanged() {
        title.textColor = isDimmed && !isHighlighted ? .tertiaryLabelColor : textColor
        subtitle.textColor = secondaryTextColor
        chevron.contentTintColor = isHighlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
        ejectButton.contentTintColor = state == .ejected || (state == .idle && isStopped) ? .systemGreen
            : isHighlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
        mountButton.contentTintColor = isHighlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
        lockBadge.contentTintColor = isHighlighted ? .selectedMenuItemTextColor : .tertiaryLabelColor
    }

    /// Some volume is not mounted and nothing else is going on.
    var canMount: Bool { state == .idle && drive.kind != .network && !drive.unmountedVolumes.isEmpty }

    var mountArea: NSRect {
        let half = Self.buttonSpacing / 2
        return NSRect(x: mountButton.frame.midX - half, y: 0, width: Self.buttonSpacing, height: bounds.height)
    }

    /// The eject button takes the end of the row, a finger's width.
    var ejectArea: NSRect {
        // Up to halfway to the mount button, so the two never overlap.
        let center = ejectButton.frame.midX
        return NSRect(x: center - Self.buttonSpacing / 2, y: 0, width: Self.buttonSpacing / 2 + 18, height: bounds.height)
    }

    /// The eject button is there to press: not for a stopped drive.
    var canEject: Bool { state == .idle && !isStopped }

    /// VoiceOver's press does the row's main action: eject, or for a
    /// stopped drive mount.
    override func accessibilityPerformPress() -> Bool {
        if canEject, let onEject { onEject(); return true }
        if canMount, let onMount { onMount(); return true }
        return false
    }

    override func click(at point: NSPoint) {
        guard state == .idle else { return }
        layoutSubtreeIfNeeded()
        if ejectArea.contains(point) {
            // A stopped drive's check mark only says so.
            if canEject { onEject?() }
        } else if canMount, mountArea.contains(point) { onMount?() }
        // Not mounted: nothing to open, and the submenu stays.
        else if !drive.mountPaths.isEmpty { onOpen?(optionHeld()) }
    }
}

/// A row with an icon and a title that acts without closing the menu.
@MainActor
final class ActionRowView: MenuRowView {
    let icon = NSImageView()
    let title = MenuRowView.label(.menuFont(ofSize: 0))
    /// Which picture the icon shows, to change it only when it changes.
    private var imageKey = ""

    convenience init(_ text: String, symbol: String, action: @escaping @MainActor () -> Void) {
        self.init(text, image: Symbols.symbol(symbol, nil), key: symbol, action: action)
    }

    init(_ text: String, image: NSImage, key: String, action: @escaping @MainActor () -> Void) {
        super.init(height: 22)
        self.action = action
        title.stringValue = text
        setAccessibilityLabel(text)
        icon.image = image
        imageKey = key
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        addSubview(title)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.inset),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        highlightChanged()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var iconKey: String { imageKey }

    func setTitle(_ text: String, image: NSImage, key: String) {
        if title.stringValue != text {
            title.stringValue = text
            setAccessibilityLabel(text)
        }
        if imageKey != key {
            imageKey = key
            icon.image = image
        }
    }

    override var isEnabled: Bool { didSet { highlightChanged() } }

    override func highlightChanged() {
        title.textColor = textColor
        icon.contentTintColor = textColor
    }
}

/// A volume in a drive's submenu: its name and space, a lock if it is
/// encrypted, and at the end its own buttons: Show in Finder and unmount
/// (or mount). A click elsewhere in the row does nothing, and the submenu
/// stays open.
@MainActor
final class VolumeRowView: MenuRowView {
    static let height: CGFloat = 34

    private(set) var volume: VolumeInfo
    var onMount: (@MainActor () -> Void)?
    var onUnmount: (@MainActor () -> Void)?
    var onShow: (@MainActor () -> Void)?

    let icon = NSImageView()
    let title = MenuRowView.label(.menuFont(ofSize: 0))
    let subtitle = MenuRowView.label(.menuFont(ofSize: NSFont.smallSystemFontSize))
    let lockBadge = NSImageView()
    let finderButton = NSImageView()
    let mountButton = NSImageView()

    init(volume: VolumeInfo) {
        self.volume = volume
        super.init(height: Self.height)
        icon.image = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        lockBadge.image = Symbols.lock
        lockBadge.toolTip = String(localized: "Encrypted", bundle: .app)
        lockBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        finderButton.image = Symbols.symbol("folder", String(localized: "Show in Finder", bundle: .app))
        finderButton.toolTip = String(localized: "Show in Finder", bundle: .app)
        for v in [icon, lockBadge, finderButton, mountButton] { v.translatesAutoresizingMaskIntoConstraints = false }

        let name = NSStackView(views: [title, lockBadge])
        name.orientation = .horizontal
        name.spacing = 4
        name.alignment = .centerY
        let text = NSStackView(views: [name, subtitle])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 0
        text.translatesAutoresizingMaskIntoConstraints = false
        for v in [icon, text, finderButton, mountButton] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: finderButton.leadingAnchor, constant: -8),
            mountButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset - 2),
            mountButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            mountButton.widthAnchor.constraint(equalToConstant: 20),
            mountButton.heightAnchor.constraint(equalToConstant: 20),
            finderButton.centerXAnchor.constraint(equalTo: mountButton.centerXAnchor, constant: -Self.buttonSpacing),
            finderButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            finderButton.widthAnchor.constraint(equalToConstant: 20),
            finderButton.heightAnchor.constraint(equalToConstant: 20),
        ])
        show()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func update(volume: VolumeInfo, enabled: Bool) {
        guard volume != self.volume || enabled != isEnabled else { return }
        self.volume = volume
        isEnabled = enabled
        show()
    }

    override var isEnabled: Bool { didSet { highlightChanged() } }

    private func show() {
        title.stringValue = volume.name
        setAccessibilityLabel(volume.name)
        subtitle.stringValue = volume.isMounted
            ? Presentation.capacity(total: volume.totalBytes, available: volume.availableBytes)
            : String(localized: "Not mounted", bundle: .app)
        lockBadge.isHidden = !volume.isEncrypted
        finderButton.isHidden = !volume.isMounted
        mountButton.image = volume.isMounted ? Symbols.unmount : Symbols.mount
        mountButton.toolTip = volume.isMounted ? String(localized: "Unmount (keep connected)", bundle: .app)
                                               : String(localized: "Mount", bundle: .app)
        icon.alphaValue = volume.isMounted ? 1 : 0.45
        highlightChanged()
    }

    override func highlightChanged() {
        let dim = !volume.isMounted && !isHighlighted
        title.textColor = dim ? .tertiaryLabelColor : textColor
        subtitle.textColor = secondaryTextColor
        icon.contentTintColor = textColor
        for b in [finderButton, mountButton] {
            b.contentTintColor = isHighlighted ? .selectedMenuItemTextColor : isEnabled ? .secondaryLabelColor : .tertiaryLabelColor
        }
        lockBadge.contentTintColor = isHighlighted ? .selectedMenuItemTextColor : .tertiaryLabelColor
    }

    var mountArea: NSRect {
        NSRect(x: mountButton.frame.midX - Self.buttonSpacing / 2, y: 0, width: Self.buttonSpacing / 2 + 18, height: bounds.height)
    }
    var finderArea: NSRect {
        NSRect(x: finderButton.frame.midX - Self.buttonSpacing / 2, y: 0, width: Self.buttonSpacing, height: bounds.height)
    }

    override func click(at point: NSPoint) {
        layoutSubtreeIfNeeded()
        if mountArea.contains(point) {
            if volume.isMounted { onUnmount?() } else { onMount?() }
        } else if volume.isMounted, finderArea.contains(point) {
            onShow?()
        }
    }

    /// VoiceOver's press: mount or unmount, as the button at the end.
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        if volume.isMounted { onUnmount?() } else { onMount?() }
        return true
    }
}

/// Check for Updates, in the menu: the check runs with the menu open and
/// its result shows in the row.
@MainActor
final class UpdateRowView: MenuRowView {
    let icon = NSImageView()
    let title = MenuRowView.label(.menuFont(ofSize: 0))
    let spinner = NSProgressIndicator()
    /// A new version found: a small button in the accent colour, as in a
    /// settings pane. The whole row clicks the same.
    let updateButton = NSButton(title: String(localized: "Update…", bundle: .app), target: nil, action: nil)
    private(set) var item: UpdateMenuItem = .check

    init() {
        super.init(height: 26)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        updateButton.bezelStyle = .push
        updateButton.controlSize = .small
        updateButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        updateButton.bezelColor = .controlAccentColor
        updateButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        updateButton.isHidden = true
        for v in [icon, title, spinner, updateButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            title.trailingAnchor.constraint(lessThanOrEqualTo: spinner.leadingAnchor, constant: -6),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            updateButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset + 4),
            updateButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: updateButton.leadingAnchor, constant: -6),
        ])
        show(.check)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ item: UpdateMenuItem) {
        self.item = item
        let text: String, symbol: String
        switch item {
        case .check:
            text = String(localized: "Check for Updates…", bundle: .app); symbol = "arrow.triangle.2.circlepath"
        case .checking:
            text = String(localized: "Checking for Updates…", bundle: .app); symbol = "arrow.triangle.2.circlepath"
        case .upToDate:
            text = String(localized: "Unmount Bar is up to date", bundle: .app); symbol = "checkmark.circle"
        case .checkFailed:
            text = String(localized: "Couldn’t check for updates", bundle: .app); symbol = "exclamationmark.triangle"
        case .update(let version):
            text = String(localized: "\(version) is available", bundle: .app); symbol = "arrow.down.circle.fill"
        case .updating(let version):
            text = String(localized: "Updating to \(version)…", bundle: .app); symbol = "arrow.down.circle"
        }
        title.stringValue = text
        setAccessibilityLabel(text)
        enclosingMenuItem?.title = text
        icon.image = Symbols.symbol(symbol, nil)
        if case .checkFailed(let message) = item { toolTip = message } else { toolTip = nil }
        if item == .checking { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        if case .update = item { updateButton.isHidden = false } else { updateButton.isHidden = true }
        // Only a result to read: no click while checking.
        isEnabled = item != .checking
        highlightChanged()
    }

    override func highlightChanged() {
        title.textColor = textColor
        switch (item, isHighlighted) {
        case (_, true): icon.contentTintColor = textColor
        case (.upToDate, _): icon.contentTintColor = .systemGreen
        case (.update, _): icon.contentTintColor = .controlAccentColor
        default: icon.contentTintColor = textColor
        }
    }
}

/// A setting with a switch, as in Control Center: a click anywhere in the
/// row flips it, and the menu stays open.
@MainActor
final class SwitchRowView: MenuRowView {
    let title = MenuRowView.label(.menuFont(ofSize: 0))
    let toggle = NSSwitch()
    var onToggle: (@MainActor (Bool) -> Void)?

    init(_ text: String) {
        super.init(height: 26)
        title.stringValue = text
        setAccessibilityLabel(text)
        toggle.controlSize = .mini
        toggle.translatesAutoresizingMaskIntoConstraints = false
        // The row takes the clicks; the switch only shows the state.
        toggle.refusesFirstResponder = true
        addSubview(title)
        addSubview(toggle)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -8),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.inset),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        action = { [weak self] in
            guard let self else { return }
            self.isOn.toggle()
            self.onToggle?(self.isOn)
        }
        highlightChanged()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var isOn: Bool {
        get { toggle.state == .on }
        set { toggle.state = newValue ? .on : .off }
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilityValue() -> Any? { isOn }

    override func highlightChanged() { title.textColor = textColor }
}

/// A menu item showing a row view.
@MainActor
final class RowItem<Row: MenuRowView>: NSMenuItem {
    let row: Row

    init(_ row: Row, title: String) {
        self.row = row
        super.init(title: title, action: nil, keyEquivalent: "")
        view = row
    }

    required init(coder: NSCoder) { fatalError("not used") }
}

/// The menu's symbols, the same size everywhere: eject, unmount, mount (the
/// unmount symbol upside down) and the lock that marks an encrypted volume.
@MainActor
enum Symbols {
    static let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)

    static func symbol(_ name: String, _ description: String?) -> NSImage {
        let base = NSImage(systemSymbolName: name, accessibilityDescription: description)!
        return base.withSymbolConfiguration(configuration) ?? base
    }

    static var eject: NSImage { symbol("eject.fill", String(localized: "Eject", bundle: .app)) }
    static var unmount: NSImage { symbol("eject", String(localized: "Unmount", bundle: .app)) }
    /// Mounting puts back what unmounting took away: its symbol upside down.
    static var mount: NSImage {
        let base = symbol("eject", nil)
        let image = NSImage(size: base.size, flipped: false) { rect in
            let flip = NSAffineTransform()
            flip.translateX(by: 0, yBy: rect.height)
            flip.scaleX(by: 1, yBy: -1)
            flip.concat()
            base.draw(in: rect)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = String(localized: "Mount", bundle: .app)
        return image
    }
    /// Not a button: says the drive is stopped and can be unplugged.
    static var stopped: NSImage { symbol("checkmark.circle.fill", String(localized: "Stopped — safe to unplug", bundle: .app)) }
    /// Not a button: says the volume is encrypted.
    static var lock: NSImage { symbol("lock.fill", String(localized: "Encrypted", bundle: .app)) }
}
