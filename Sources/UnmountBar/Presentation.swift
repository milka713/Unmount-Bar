import AppKit
import UnmountBarCore

/// How drives and processes are named and pictured. Nothing here reads from
/// the external disks: their pictures are system symbols, not the volume's
/// own icon, which would wake a sleeping hard disk.
@MainActor
enum Presentation {
    static let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    static func kindName(_ kind: DriveKind) -> String {
        switch kind {
        case .usb: "USB"
        case .thunderbolt: "Thunderbolt"
        case .sdCard: String(localized: "SD Card", bundle: .app)
        case .diskImage: String(localized: "Disk Image", bundle: .app)
        case .network: String(localized: "Network", bundle: .app)
        case .other: String(localized: "External", bundle: .app)
        }
    }

    static func symbol(_ kind: DriveKind) -> String {
        switch kind {
        case .usb, .thunderbolt, .other: "externaldrive.fill"
        case .sdCard: "sdcard.fill"
        case .diskImage: "opticaldisc.fill"
        case .network: "network"
        }
    }

    /// "WD Elements · USB · 1.2 TB free of 2 TB"
    static func details(_ drive: Drive) -> String {
        var parts: [String] = []
        if let model = drive.model { parts.append(model) }
        parts.append(kindName(drive.kind))
        parts.append(drive.isMounted || drive.volumes.isEmpty
                     ? capacity(total: drive.totalBytes, available: drive.availableBytes)
                     : String(localized: "Not mounted", bundle: .app))
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func capacity(total: Int64?, available: Int64?) -> String {
        guard let total else { return "" }
        let t = bytes.string(fromByteCount: total)
        guard let available else { return t }
        return String(localized: "\(bytes.string(fromByteCount: available)) free of \(t)", bundle: .app)
    }

    /// A symbol in a filled circle, the way macOS's own menu bar menus show
    /// networks and devices.
    static func circle(_ symbol: String, tint: NSColor? = nil, size: CGFloat = 26) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            (tint ?? NSColor.tertiaryLabelColor.withAlphaComponent(0.22)).setFill()
            NSBezierPath(ovalIn: rect).fill()
            let config = NSImage.SymbolConfiguration(pointSize: size * 0.46, weight: .medium)
                .applying(.init(paletteColors: [tint == nil ? .labelColor : .white]))
            if let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                let g = glyph.size
                glyph.draw(in: NSRect(x: (size - g.width) / 2, y: (size - g.height) / 2, width: g.width, height: g.height))
            }
            return true
        }
        return image
    }

    static func driveImage(_ drive: Drive, busy: Bool) -> NSImage {
        circle(symbol(drive.kind), tint: busy ? .controlAccentColor : nil)
    }

    // MARK: Processes

    struct ProcessLook {
        let title: String
        let subtitle: String
        let image: NSImage
        let role: ProcessRole
        let canEnd: Bool
    }

    static func look(_ b: Blocker, on drive: Drive?, iconSize: CGFloat = 26) -> ProcessLook {
        let role = ProcessCatalog.role(of: b.name, pid: b.pid)
        let app = NSRunningApplication(processIdentifier: b.pid)
        let isApp = app.map { $0.activationPolicy == .regular } ?? false
        let title = isApp ? (app?.localizedName ?? b.name) : ProcessCatalog.friendlyName(for: role, name: b.name)

        let subtitle: String
        if let writing = b.files.first(where: \.isWritable) {
            subtitle = String(localized: "Writing to “\((writing.path as NSString).lastPathComponent)”", bundle: .app)
        } else if let file = b.files.first {
            subtitle = String(localized: "Has “\((file.path as NSString).lastPathComponent)” open", bundle: .app)
        } else if b.hasWorkingDirectory && role != .shell {
            subtitle = String(localized: "Working in a folder on the disk", bundle: .app)
        } else if let text = ProcessCatalog.explanation(for: role) {
            subtitle = text
        } else if b.isPrivileged {
            subtitle = String(localized: "System process", bundle: .app)
        } else {
            subtitle = String(localized: "Using files on the disk", bundle: .app)
        }

        let image: NSImage
        // An app's icon, unless the app itself lives on this disk: its icon
        // would then be read from the disk.
        let onDisk = drive?.mountPaths.contains { b.path?.hasPrefix($0 + "/") == true } ?? false
        if isApp, !onDisk, let icon = app?.icon {
            icon.size = NSSize(width: iconSize, height: iconSize)
            image = icon
        } else {
            image = circle(symbol(for: role), size: iconSize)
        }
        return ProcessLook(title: title, subtitle: subtitle, image: image, role: role,
                           canEnd: ProcessCatalog.mayTerminate(name: b.name, pid: b.pid))
    }

    static func symbol(for role: ProcessRole) -> String {
        switch role {
        case .spotlight: "magnifyingglass"
        case .timeMachine: "clock.arrow.circlepath"
        case .photos: "photo.on.rectangle"
        case .quickLook: "eye"
        case .systemService, .protected: "gearshape.2"
        case .shell: "terminal"
        case .other: "app"
        }
    }
}
