import AppKit
import Observation
import SwiftUI
import UnmountBarCore

/// The window shown when a disk cannot be ejected: a system alert, so it
/// looks like macOS's own on every version (Liquid Glass on macOS 26 and
/// later), with the processes holding the disk listed in it. The list stays
/// current while the alert is open, and once nothing holds the disk any
/// more the eject is tried again without waiting for a click.
@MainActor
enum BlockedAlert {
    /// Raised when the list empties: try the eject again.
    nonisolated static let retryResponse = NSApplication.ModalResponse(rawValue: 9_001)

    /// An alert ready to show, with the choice behind each button.
    struct Prepared {
        let alert: NSAlert
        let choices: [BlockedChoice]
        /// The live list of processes, when the alert shows one.
        let model: BlockerListModel?

        /// The user's answer for the alert's response; an "Eject Anyway"
        /// counts only once `confirm` agrees.
        func choice(for response: NSApplication.ModalResponse, confirm: () -> Bool) -> BlockedChoice {
            if response == BlockedAlert.retryResponse { return .retry }
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            guard choices.indices.contains(index) else { return .cancel }
            let choice = choices[index]
            if choice == .ejectAnyway, !confirm() { return .cancel }
            return choice
        }
    }

    static func ask(_ context: BlockedContext) -> BlockedChoice {
        let prepared = prepare(context)
        prepared.model?.cleared = { NSApp.stopModal(withCode: retryResponse) }
        prepared.model?.start()
        let response = present(prepared.alert)
        prepared.model?.stop()
        return prepared.choice(for: response) {
            present(forceAlert(context.drive, action: context.action)) == .alertFirstButtonReturn
        }
    }

    static func prepare(_ context: BlockedContext, scan: @escaping BlockerListModel.Scan = BlockerListModel.liveScan) -> Prepared {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = Presentation.circle(Presentation.symbol(context.drive.kind), size: 64)
        let name = context.drive.displayName
        let unmount = context.action == .unmount
        alert.messageText = unmount ? String(localized: "“\(name)” can’t be unmounted", bundle: .app)
                                    : String(localized: "“\(name)” can’t be ejected", bundle: .app)

        var choices: [BlockedChoice] = []
        func button(_ title: String, _ choice: BlockedChoice, destructive: Bool = false) {
            let b = alert.addButton(withTitle: title)
            b.hasDestructiveAction = destructive
            choices.append(choice)
        }
        let anyPrivileged = context.blockers.contains(where: \.isPrivileged)
        switch context.stage {
        case .blocked:
            alert.informativeText = unmount
                ? String(localized: "These programs are using the disk. Unmount Bar can quit them and then unmount the disk. Programs with unsaved changes will offer to save them.", bundle: .app)
                : String(localized: "These programs are using the disk. Unmount Bar can quit them and then eject the disk. Programs with unsaved changes will offer to save them.", bundle: .app)
            button(unmount ? String(localized: "Quit Programs and Unmount", bundle: .app)
                           : String(localized: "Quit Programs and Eject", bundle: .app), .quitAndEject)
            button(String(localized: "Cancel", bundle: .app), .cancel)
        case .stillRunning:
            alert.informativeText = String(localized: "Some programs did not quit. You can force them to quit, but anything they haven’t saved will be lost.", bundle: .app)
            button(unmount ? String(localized: "Force Quit and Unmount", bundle: .app)
                           : String(localized: "Force Quit and Eject", bundle: .app), .forceQuitAndEject, destructive: true)
            button(String(localized: "Cancel", bundle: .app), .cancel)
            button(anyway(unmount), .ejectAnyway, destructive: true)
        case .unknownBlocker:
            alert.informativeText = unmount
                ? String(localized: "macOS didn’t say which program is using the disk. It may be a system service that finishes in a moment: try again. Unmounting anyway may lose data that hasn’t been written yet.", bundle: .app)
                : String(localized: "macOS didn’t say which program is using the disk. It may be a system service that finishes in a moment: try again. Ejecting anyway may lose data that hasn’t been written yet.", bundle: .app)
            button(String(localized: "Try Again", bundle: .app), .retry)
            button(String(localized: "Cancel", bundle: .app), .cancel)
            button(anyway(unmount), .ejectAnyway, destructive: true)
        }
        if anyPrivileged, context.stage != .unknownBlocker {
            alert.informativeText += "\n\n" + String(localized: "Ending system services needs an administrator password.", bundle: .app)
        }
        // Escape cancels.
        if let cancel = choices.firstIndex(of: .cancel) {
            alert.buttons[cancel].keyEquivalent = "\u{1b}"
        }

        var model: BlockerListModel?
        if context.stage != .unknownBlocker {
            let m = BlockerListModel(drive: context.drive, blockers: context.blockers, dissenter: context.dissenter, scan: scan)
            let host = NSHostingView(rootView: BlockerList(model: m))
            host.frame.size = NSSize(width: 340, height: host.fittingSize.height)
            host.sizingOptions = [.intrinsicContentSize]
            alert.accessoryView = host
            model = m
        }
        alert.layout()
        return Prepared(alert: alert, choices: choices, model: model)
    }

    static func anyway(_ unmount: Bool) -> String {
        unmount ? String(localized: "Unmount Anyway", bundle: .app) : String(localized: "Eject Anyway", bundle: .app)
    }

    /// The second question before a forced unmount.
    static func forceAlert(_ drive: Drive, action: DriveAction = .eject) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        let name = drive.displayName
        alert.messageText = action == .unmount ? String(localized: "Unmount “\(name)” anyway?", bundle: .app)
                                               : String(localized: "Eject “\(name)” anyway?", bundle: .app)
        alert.informativeText = String(localized: "Programs still have files open on this disk. Anything they haven’t saved will be lost, and files being written may be damaged.", bundle: .app)
        alert.addButton(withTitle: anyway(action == .unmount)).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel", bundle: .app)).keyEquivalent = "\u{1b}"
        return alert
    }

    /// One process, asked from the drive's menu: "Quit Preview?"
    static func confirmQuit(_ title: String, privileged: Bool) -> Bool {
        present(quitAlert(title, privileged: privileged)) == .alertFirstButtonReturn
    }

    static func quitAlert(_ title: String, privileged: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Quit “\(title)”?", bundle: .app)
        alert.informativeText = privileged
            ? String(localized: "It is a system process: macOS will ask for an administrator password.", bundle: .app)
            : String(localized: "If it has unsaved changes, it will offer to save them.", bundle: .app)
        alert.addButton(withTitle: String(localized: "Quit", bundle: .app))
        alert.addButton(withTitle: String(localized: "Cancel", bundle: .app)).keyEquivalent = "\u{1b}"
        return alert
    }

    /// The password of an encrypted volume, to mount it. Nil if cancelled.
    /// `error` is what went wrong with the last try.
    static func askPassword(_ volume: VolumeInfo, error: String?) -> String? {
        let (alert, field) = passwordAlert(volume, error: error)
        alert.window.initialFirstResponder = field
        guard present(alert) == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    static func passwordAlert(_ volume: VolumeInfo, error: String?) -> (NSAlert, NSSecureTextField) {
        let alert = NSAlert()
        alert.icon = Presentation.circle("lock.fill", size: 64)
        alert.messageText = String(localized: "Enter the password for “\(volume.name)”", bundle: .app)
        alert.informativeText = error.map { String(localized: "That didn’t work: \($0)", bundle: .app) }
            ?? String(localized: "The volume is encrypted. macOS locks it whenever it is unmounted.", bundle: .app)
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = String(localized: "Password", bundle: .app)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Mount", bundle: .app))
        alert.addButton(withTitle: String(localized: "Cancel", bundle: .app)).keyEquivalent = "\u{1b}"
        return (alert, field)
    }

    static func showMountFailure(_ volume: VolumeInfo, message: String?) {
        present(mountFailureAlert(volume, message: message))
    }

    static func mountFailureAlert(_ volume: VolumeInfo, message: String?) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "“\(volume.name)” couldn’t be mounted", bundle: .app)
        alert.informativeText = message ?? String(localized: "macOS reported an error. Try again in a moment.", bundle: .app)
        alert.addButton(withTitle: String(localized: "OK", bundle: .app))
        return alert
    }

    /// "Eject all disks?", before Eject All.
    static func confirmEjectAll(_ drives: [Drive]) -> Bool {
        present(ejectAllAlert(drives)) == .alertFirstButtonReturn
    }

    static func ejectAllAlert(_ drives: [Drive]) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "Eject all disks?", bundle: .app)
        let names = drives.map { "“\($0.displayName)”" }.joined(separator: ", ")
        alert.informativeText = String(localized: "These disks will be ejected one after another: \(names).", bundle: .app)
        alert.icon = Presentation.circle("eject.fill", size: 64)
        alert.addButton(withTitle: String(localized: "Eject All", bundle: .app))
        alert.addButton(withTitle: String(localized: "Cancel", bundle: .app)).keyEquivalent = "\u{1b}"
        return alert
    }

    static func showFailure(_ drive: Drive, message: String?) {
        present(failureAlert(drive, message: message))
    }

    static func failureAlert(_ drive: Drive, message: String?) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "“\(drive.displayName)” couldn’t be ejected", bundle: .app)
        alert.informativeText = message ?? String(localized: "macOS reported an error. Try again in a moment.", bundle: .app)
        alert.addButton(withTitle: String(localized: "OK", bundle: .app))
        return alert
    }

    /// Shows an alert on whichever space is in front, full-screen ones
    /// included (Unmount Bar is an agent app), and waits for the answer.
    @discardableResult
    static func present(_ alert: NSAlert) -> NSApplication.ModalResponse {
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }
}

/// The processes holding a disk, rescanned every two seconds while shown.
@MainActor
@Observable
final class BlockerListModel {
    let drive: Drive
    private(set) var blockers: [Blocker]
    /// Finds the processes using these mount points, the dissenter among
    /// them, off the main thread.
    typealias Scan = @Sendable (_ mountPaths: [String], _ dissenter: pid_t?) async -> [Blocker]
    static let liveScan: Scan = { await BlockerScanner.scanInBackground(mountPaths: $0, dissenter: $1) }

    private let dissenter: pid_t?
    private let scan: Scan
    private let interval: Duration
    @ObservationIgnored var cleared: (@MainActor () -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(drive: Drive, blockers: [Blocker], dissenter: pid_t?, scan: @escaping Scan = BlockerListModel.liveScan,
         interval: Duration = .seconds(2)) {
        self.drive = drive
        self.blockers = blockers
        self.dissenter = dissenter
        self.scan = scan
        self.interval = interval
    }

    var isRunning: Bool { task != nil }

    func start() {
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.interval else { return }
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                let paths = self.drive.mountPaths
                // The dissenter only while it is still running.
                let d = self.dissenter.flatMap { BlockerScanner.isAlive($0) ? $0 : nil }
                let now = await self.scan(paths, d)
                guard !Task.isCancelled else { return }
                if now != self.blockers { self.blockers = now }
                if now.isEmpty {
                    self.task = nil
                    self.cleared?()
                    return
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

struct BlockerList: View {
    let model: BlockerListModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.blockers.enumerated()), id: \.element.pid) { index, blocker in
                if index > 0 { Divider().padding(.leading, 44) }
                BlockerRow(look: Presentation.look(blocker, on: model.drive, iconSize: 28),
                           writing: blocker.isWriting)
            }
        }
        .padding(.vertical, 4)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .frame(width: 340)
        .animation(.default, value: model.blockers)
    }
}

private struct BlockerRow: View {
    let look: Presentation.ProcessLook
    let writing: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: look.image)
                .resizable()
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(look.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(look.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(writing ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if !look.canEnd {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .help(String(localized: "Part of macOS. It cannot be ended.", bundle: .app))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}
