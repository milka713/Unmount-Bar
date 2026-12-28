import AppKit

/// The menu bar glyph, drawn in code as a template image so macOS colours it
/// for the menu bar's appearance: the eject triangle over a drive with its
/// light. It matches the app icon.
enum MenuBarIcon {
    enum State {
        /// No external disk connected: the drive in outline.
        case empty
        /// One or more connected: the drive filled.
        case connected
        /// An eject in progress: dimmed.
        case working
    }

    static func image(_ state: State) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            let alpha: CGFloat = state == .working ? 0.45 : 1
            NSColor.black.withAlphaComponent(alpha).setFill()
            NSColor.black.withAlphaComponent(alpha).setStroke()

            // The triangle, with rounded corners.
            let triangle = NSBezierPath()
            triangle.move(to: NSPoint(x: 9, y: 16.6))
            triangle.line(to: NSPoint(x: 14.6, y: 10.2))
            triangle.line(to: NSPoint(x: 3.4, y: 10.2))
            triangle.close()
            triangle.lineJoinStyle = .round
            triangle.lineWidth = 1.4
            triangle.fill()
            triangle.stroke()

            // The drive.
            let body = NSRect(x: 2.2, y: 1.6, width: 13.6, height: 6)
            if state == .empty {
                let outline = NSBezierPath(roundedRect: body.insetBy(dx: 0.7, dy: 0.7), xRadius: 1.6, yRadius: 1.6)
                outline.lineWidth = 1.4
                outline.stroke()
                NSBezierPath(ovalIn: NSRect(x: 11.6, y: 3.7, width: 1.9, height: 1.9)).fill()
            } else {
                let drive = NSBezierPath(roundedRect: body, xRadius: 2, yRadius: 2)
                // The light, cut out of the body.
                drive.append(NSBezierPath(ovalIn: NSRect(x: 11.6, y: 3.7, width: 1.9, height: 1.9)).reversed)
                drive.fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "WhoLocks"
        return image
    }
}
