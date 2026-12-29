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

    let icon = NSImageView()
    let title = MenuRowView.label(.menuFont(ofSize: 0))
    let subtitle = MenuRowView.label(.menuFont(ofSize: NSFont.smallSystemFontSize))
    let ejectButton = NSImageView()
    /// Shown while some volume is not mounted, before the eject button.
    let mountButton = NSImageView()
    let spinner = NSProgressIndicator()
    private let chevron = NSImageView()

    init(drive: Drive) {
        self.drive = drive
        super.init(height: Self.height)
        setAccessibilityLabel(drive.displayName)

        icon.translatesAutoresizingMaskIntoConstraints = false
        ejectButton.translatesAutoresizingMaskIntoConstraints = false
        ejectButton.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        ejectButton.toolTip = String(localized: "Eject", bundle: .app)
        mountButton.translatesAutoresizingMaskIntoConstraints = false
        mountButton.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        mountButton.toolTip = String(localized: "Mount", bundle: .app)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        chevron.translatesAutoresizingMaskIntoConstraints = false

        let text = NSStackView(views: [title, subtitle])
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
            mountButton.centerXAnchor.constraint(equalTo: ejectButton.centerXAnchor, constant: -34),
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

    func update(drive: Drive, ejecting: Bool) {
        update(drive: drive, activity: ejecting ? .ejecting : nil)
    }

    /// The drive as it is now, and what is being done to it.
    func update(drive: Drive, activity: DriveActivity?) {
        guard state != .ejected else { return }
        let newState: State = activity == nil ? .idle : .ejecting
        guard drive != self.drive || newState != state || (activity != nil && activity != self.activity) else { return }
        self.drive = drive
        if let activity { self.activity = activity }
        state = newState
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
            subtitle.stringValue = Presentation.details(drive)
            ejectButton.isHidden = false
            ejectButton.image = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: String(localized: "Eject", bundle: .app))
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
        mountButton.isHidden = !canMount
        let locked = drive.unmountedVolumes.contains(where: \.isEncrypted)
        mountButton.image = NSImage(systemSymbolName: locked ? "lock.circle" : "arrow.up.circle",
                                    accessibilityDescription: String(localized: "Mount", bundle: .app))
        icon.image = Presentation.driveImage(drive, busy: state == .ejecting)
        // Not mounted: shown dimmer, as Finder shows an unavailable item.
        icon.alphaValue = isDimmed ? 0.45 : 1
        highlightChanged()
    }

    /// Not mounted: the name greyed out, as Finder greys what isn't there.
    var isDimmed: Bool { !drive.isMounted && !drive.volumes.isEmpty && state != .ejected }

    override func highlightChanged() {
        title.textColor = isDimmed && !isHighlighted ? .tertiaryLabelColor : textColor
        subtitle.textColor = secondaryTextColor
        chevron.contentTintColor = isHighlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
        ejectButton.contentTintColor = state == .ejected ? .systemGreen
            : isHighlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
        mountButton.contentTintColor = isHighlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
    }

    /// Some volume is not mounted and nothing else is going on.
    var canMount: Bool { state == .idle && drive.kind != .network && !drive.unmountedVolumes.isEmpty }

    var mountArea: NSRect {
        let center = mountButton.frame.midX
        return NSRect(x: center - 15, y: 0, width: 30, height: bounds.height)
    }

    /// The eject button takes the end of the row, a finger's width.
    var ejectArea: NSRect {
        let center = ejectButton.frame.midX
        return NSRect(x: center - 18, y: 0, width: 36, height: bounds.height)
    }

    /// VoiceOver's press ejects, as the button would.
    override func accessibilityPerformPress() -> Bool {
        guard state == .idle, let onEject else { return false }
        onEject()
        return true
    }

    override func click(at point: NSPoint) {
        guard state == .idle else { return }
        layoutSubtreeIfNeeded()
        if ejectArea.contains(point) { onEject?() }
        else if canMount, mountArea.contains(point) { onMount?() }
    }
}

/// A row with an icon and a title that acts without closing the menu.
@MainActor
final class ActionRowView: MenuRowView {
    let icon = NSImageView()
    let title = MenuRowView.label(.menuFont(ofSize: 0))

    init(_ text: String, symbol: String, action: @escaping @MainActor () -> Void) {
        super.init(height: 22)
        self.action = action
        title.stringValue = text
        setAccessibilityLabel(text)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: symbol)
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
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

    func setTitle(_ text: String, symbol: String) {
        guard title.stringValue != text || icon.image?.accessibilityDescription != symbol else { return }
        title.stringValue = text
        setAccessibilityLabel(text)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: symbol)
    }

    override var isEnabled: Bool { didSet { highlightChanged() } }

    override func highlightChanged() {
        title.textColor = textColor
        icon.contentTintColor = textColor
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
