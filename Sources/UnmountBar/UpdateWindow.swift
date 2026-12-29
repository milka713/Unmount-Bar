import AppKit
import SwiftUI
import UnmountBarCore

/// What the update's window says at each step: the result of a check, the
/// offer, the download and the install.
struct UpdateView: View {
    let updater: Updater

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var content: some View {
        switch updater.state {
        case .idle, .checking:
            heading(String(localized: "Checking for Updates…", bundle: .app))
            ProgressView().progressViewStyle(.linear)
            buttons {
                Button(String(localized: "Cancel", bundle: .app)) { updater.dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

        case .upToDate:
            heading(String(localized: "Unmount Bar is up to date", bundle: .app))
            detail(String(localized: "Version \(updater.currentVersion) is the newest version.", bundle: .app))
            buttons {
                Button(String(localized: "OK", bundle: .app)) { updater.dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

        case .available(let release):
            heading(String(localized: "A new version of Unmount Bar is available", bundle: .app))
            detail(String(localized: "Unmount Bar \(release.version) is available. You have \(updater.currentVersion).", bundle: .app))
            if updater.isSkipped(release) {
                detail(String(localized: "You skipped this version earlier.", bundle: .app))
            }
            Link(String(localized: "Release Notes", bundle: .app), destination: release.page)
                .font(.callout)
            HStack {
                Button(String(localized: "Skip This Version", bundle: .app)) { updater.skip() }
                Spacer()
                Button(String(localized: "Later", bundle: .app)) { updater.later() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Install Update", bundle: .app)) { updater.install() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)

        case .waiting(let release):
            heading(String(localized: "Updating to \(release.version)", bundle: .app))
            detail(String(localized: "Waiting for Unmount Bar to finish with the disk. The update continues by itself.", bundle: .app))
            ProgressView().progressViewStyle(.linear)
            buttons {
                Button(String(localized: "Cancel", bundle: .app)) { updater.cancel() }
                    .keyboardShortcut(.cancelAction)
            }

        case .downloading(let release, let fraction):
            heading(String(localized: "Updating to \(release.version)", bundle: .app))
            detail(String(localized: "Downloading…", bundle: .app))
            ProgressView(value: fraction).progressViewStyle(.linear)
            buttons {
                Button(String(localized: "Cancel", bundle: .app)) { updater.cancel() }
                    .keyboardShortcut(.cancelAction)
            }

        case .installing(let release):
            heading(String(localized: "Updating to \(release.version)", bundle: .app))
            detail(String(localized: "Installing… Unmount Bar will reopen by itself.", bundle: .app))
            ProgressView().progressViewStyle(.linear)

        case .failed(let message):
            heading(String(localized: "The update didn’t work", bundle: .app))
            detail(message)
            buttons {
                if let page = updater.releasesPage {
                    Button(String(localized: "Open Releases Page", bundle: .app)) {
                        NSWorkspace.shared.open(page)
                        updater.dismiss()
                    }
                }
                Button(String(localized: "OK", bundle: .app)) { updater.dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.headline)
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack {
            Spacer()
            content()
        }
        .padding(.top, 4)
    }
}

/// The update's own small window: an ordinary window in front when it
/// appears, which other windows can cover, moved by dragging anywhere in
/// it. Shown while the updater has something to say, gone when it hasn't.
@MainActor
final class UpdateWindow: NSObject, NSWindowDelegate {
    private let updater: Updater
    private(set) var window: NSWindow?
    /// The menu closes before the window shows.
    var willShow: (@MainActor () -> Void)?

    init(updater: Updater) {
        self.updater = updater
        super.init()
        updater.onShow = { [weak self] in self?.show(force: true) }
        watch()
    }

    var isVisible: Bool { window?.isVisible == true }

    private func watch() {
        let wanted = withObservationTracking { updater.wantsWindow } onChange: { [weak self] in
            Task { @MainActor in self?.watch() }
        }
        if wanted { show(force: false) } else { window?.orderOut(nil) }
    }

    private func show(force: Bool) {
        if window == nil {
            let host = NSHostingController(rootView: UpdateView(updater: updater))
            host.sizingOptions = .preferredContentSize
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.title = String(localized: "Unmount Bar Update", bundle: .app)
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            w.delegate = self
            w.center()
            window = w
        }
        guard force || window?.isVisible == false else { return }
        willShow?()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The close button: the same as Later, Cancel or OK.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if case .installing = updater.state { return false }
        updater.dismiss()
        return !updater.wantsWindow
    }
}
