import AppKit
import Testing
@testable import UnmountBar
@testable import UnmountBarCore

@MainActor
@Suite("Presentation")
struct PresentationTests {
    func drive(_ kind: DriveKind, model: String? = "WD Elements", total: Int64? = 2_000_000_000_000,
               free: Int64? = 1_200_000_000_000) -> Drive {
        Drive(id: "disk4", model: model, kind: kind, isEjectable: true, volumes: [
            VolumeInfo(bsdName: "disk4s1", name: "Photos", mountPath: "/Volumes/Photos", format: nil,
                       totalBytes: total, availableBytes: free, isReadOnly: false),
        ])
    }

    @Test func details() {
        let text = Presentation.details(drive(.usb))
        #expect(text.hasPrefix("WD Elements · USB · "))
        #expect(text.contains(Presentation.bytes.string(fromByteCount: 2_000_000_000_000)))
        #expect(Presentation.details(drive(.diskImage, model: nil, total: nil)) == Presentation.kindName(.diskImage))
    }

    @Test func capacity() {
        #expect(Presentation.capacity(total: nil, available: 5) == "")
        #expect(Presentation.capacity(total: 1000, available: nil) == Presentation.bytes.string(fromByteCount: 1000))
        let both = Presentation.capacity(total: 1_000_000, available: 500_000)
        #expect(both.contains(Presentation.bytes.string(fromByteCount: 500_000)))
        #expect(both.contains(Presentation.bytes.string(fromByteCount: 1_000_000)))
    }

    @Test(arguments: [DriveKind.usb, .thunderbolt, .sdCard, .diskImage, .network, .other])
    func everyKindHasNameAndSymbol(_ kind: DriveKind) {
        #expect(!Presentation.kindName(kind).isEmpty)
        #expect(NSImage(systemSymbolName: Presentation.symbol(kind), accessibilityDescription: nil) != nil)
        let image = Presentation.driveImage(drive(kind), busy: kind == .usb)
        #expect(image.size == NSSize(width: 26, height: 26))
        #expect(image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)
    }

    @Test(arguments: [ProcessRole.spotlight, .timeMachine, .photos, .quickLook, .systemService, .shell, .protected, .other])
    func everyRoleHasSymbol(_ role: ProcessRole) {
        #expect(NSImage(systemSymbolName: Presentation.symbol(for: role), accessibilityDescription: nil) != nil)
    }

    func blocker(_ name: String, pid: pid_t = 4242, privileged: Bool = false, files: [OpenFile] = [],
                 cwd: Bool = false, path: String? = nil) -> Blocker {
        Blocker(pid: pid, name: name, path: path, isPrivileged: privileged, files: files,
                hasWorkingDirectory: cwd, isDissenter: false)
    }

    @Test func subtitles() {
        let d = drive(.usb)
        let writing = Presentation.look(blocker("vlc", files: [OpenFile(path: "/Volumes/Photos/a.mov", isWritable: true),
                                                               OpenFile(path: "/Volumes/Photos/b.txt", isWritable: false)]), on: d)
        #expect(writing.subtitle.contains("a.mov"))
        let reading = Presentation.look(blocker("vlc", files: [OpenFile(path: "/Volumes/Photos/b.txt", isWritable: false)]), on: d)
        #expect(reading.subtitle.contains("b.txt"))
        #expect(reading.subtitle != writing.subtitle)
        let cwd = Presentation.look(blocker("python3", cwd: true), on: d)
        #expect(!cwd.subtitle.isEmpty)
        let shell = Presentation.look(blocker("zsh", cwd: true), on: d)
        #expect(shell.subtitle == ProcessCatalog.explanation(for: .shell))
        #expect(shell.role == .shell)
        let spotlight = Presentation.look(blocker("mds_stores", privileged: true), on: d)
        #expect(spotlight.title == ProcessCatalog.friendlyName(for: .spotlight, name: "mds_stores"))
        #expect(spotlight.canEnd)
        let system = Presentation.look(blocker("somed", privileged: true), on: d)
        #expect(!system.subtitle.isEmpty)
        let plain = Presentation.look(blocker("tool"), on: d)
        #expect(!plain.subtitle.isEmpty)
        #expect(plain.subtitle != system.subtitle)
        let finder = Presentation.look(blocker("Finder"), on: d)
        #expect(!finder.canEnd)
        #expect(plain.image.size == NSSize(width: 26, height: 26))
        #expect(Presentation.look(blocker("tool"), on: nil, iconSize: 28).image.size == NSSize(width: 28, height: 28))
    }

    @Test func runningAppUsesItsNameAndIcon() throws {
        // This test process is no regular app; Finder is, and is always running.
        let finder = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        let look = Presentation.look(blocker("Finder", pid: finder.processIdentifier,
                                             path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"), on: drive(.usb))
        #expect(look.title == finder.localizedName)
        #expect(look.image.size == NSSize(width: 26, height: 26))
        #expect(!look.canEnd)
    }

    @Test func menuBarIcon() {
        for state in [MenuBarIcon.State.empty, .connected, .working] {
            let image = MenuBarIcon.image(state)
            #expect(image.isTemplate)
            #expect(image.size == NSSize(width: 18, height: 18))
            #expect(image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil)
        }
    }

    @Test func subtitlesOnMenuItems() {
        let item = NSMenuItem(title: "Photos", action: nil, keyEquivalent: "")
        item.setSubtitle("USB")
        #expect(item.subtitleText == "USB")
        if #available(macOS 14.4, *) { #expect(item.subtitle == "USB") }
        item.setSubtitle("")
        #expect(item.subtitleText == "")
        let a = NSMenuItem(title: "A", action: nil, keyEquivalent: "")
        let b = NSMenuItem(title: "A", action: nil, keyEquivalent: "")
        #expect(StatusMenu.signature(a) == StatusMenu.signature(b))
        b.state = .on
        #expect(StatusMenu.signature(a) != StatusMenu.signature(b))
    }

    @Test func actionItemRuns() {
        var ran = false
        let item = ActionItem("Go", key: "g") { ran = true }
        #expect(item.keyEquivalent == "g")
        #expect(item.target === item)
        if let action = item.action { _ = item.target?.perform(action, with: item) }
        #expect(ran)
    }
}
