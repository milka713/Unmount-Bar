import AppKit
import SwiftUI
import Testing
@testable import UnmountBar
@testable import UnmountBarCore

/// Steps that record what was done, with a download that can be made to
/// wait, fail or report progress.
final class FakeSteps: UpdateSteps, @unchecked Sendable {
    private let lock = NSLock()
    var replaceable = true
    var downloadError: Error?
    var unpackError: Error?
    var replaceError: Error?
    /// The download waits (until cancelled) when set.
    var downloadHangs = false
    /// Runs as the download starts.
    var onDownload: (@Sendable () async -> Void)?
    private var _folders: [URL] = []
    private var _replaced: [(URL, URL)] = []
    private var _downloads = 0

    var folders: [URL] { lock.withLock { _folders } }
    var replaced: [(URL, URL)] { lock.withLock { _replaced } }
    var downloads: Int { lock.withLock { _downloads } }

    func checkReplaceable(_ target: URL) throws {
        if !replaceable { throw UpdateError.cannotReplace(target.deletingLastPathComponent().path) }
    }

    func workFolder(next target: URL) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wl-fake-update-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        lock.withLock { _folders.append(folder) }
        return folder
    }

    func download(_ release: AppRelease, into folder: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        lock.withLock { _downloads += 1 }
        await onDownload?()
        let image = folder.appendingPathComponent("UnmountBar-\(release.version).dmg")
        try Data("part".utf8).write(to: image)
        progress(0.5)
        if downloadHangs { try await Task.sleep(for: .seconds(60)) }
        if let downloadError { throw downloadError }
        return image
    }

    func unpack(_ image: URL, into folder: URL) async throws -> URL {
        if let unpackError { throw unpackError }
        let app = folder.appendingPathComponent("Unmount Bar.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        return app
    }

    func replace(_ target: URL, with app: URL) throws {
        if let replaceError { throw replaceError }
        lock.withLock { _replaced.append((target, app)) }
    }
}

@MainActor
final class FakeGate: UpdateGate {
    var isBusy = false
    private(set) var isHeld = false
    func hold() -> Bool {
        guard !isBusy else { return false }
        isHeld = true
        return true
    }
    func release() { isHeld = false }
}

@MainActor
@Suite("Updater", .serialized)
struct UpdaterTests {
    static let release = AppRelease(version: "0.3.0-alpha", page: URL(string: "https://github.com/o/r/releases/tag/v0.3.0-alpha")!,
                                    image: URL(string: "https://example.com/UnmountBar-0.3.0-alpha.dmg")!,
                                    checksum: URL(string: "https://example.com/UnmountBar-0.3.0-alpha.dmg.sha256")!)

    static func feed(_ version: String) -> Data {
        let list: [[String: Any]] = [[
            "tag_name": "v\(version)", "html_url": "https://github.com/o/r/releases/tag/v\(version)",
            "draft": false, "prerelease": version.contains("-"),
            "assets": [["name": "UnmountBar-\(version).dmg", "browser_download_url": "https://example.com/UnmountBar-\(version).dmg"],
                       ["name": "UnmountBar-\(version).dmg.sha256", "browser_download_url": "https://example.com/UnmountBar-\(version).dmg.sha256"]],
        ]]
        return try! JSONSerialization.data(withJSONObject: list)
    }

    final class Box: @unchecked Sendable { var relaunched: [URL] = [] }

    func make(feed: Data? = UpdaterTests.feed("0.3.0-alpha"), fetchError: Error? = nil, repository: String? = "o/r",
              steps: FakeSteps = FakeSteps(), gate: FakeGate = FakeGate(), box: Box = Box()) -> (Updater, UserDefaults) {
        let defaults = UserDefaults(suiteName: "wl-updater-\(UUID())")!
        let updater = Updater(repository: repository, currentVersion: "0.2.1-alpha", gate: gate, steps: steps,
                              fetch: { _ in
                                  if let fetchError { throw fetchError }
                                  return feed ?? Data()
                              },
                              target: URL(fileURLWithPath: "/Applications/Unmount Bar.app"),
                              relaunch: { box.relaunched.append($0) }, defaults: defaults)
        updater.waitInterval = .milliseconds(10)
        return (updater, defaults)
    }

    /// Checks, and opens the offer it found from the menu.
    func available(_ u: Updater) async -> Bool {
        guard await until(.seconds(30), { u.pending != nil && u.state == .idle }) else { return false }
        u.menuClicked()
        if case .available = u.state { return true }
        return false
    }

    // MARK: Checking

    @Test func findsANewerVersionInTheMenu() async {
        let (u, _) = make()
        var changes = 0
        u.onChange = { changes += 1 }
        #expect(u.menuItem == .check)
        #expect(!u.wantsWindow)
        u.menuClicked()
        #expect(u.state == .checking)
        #expect(u.menuItem == .checking)
        #expect(!u.wantsWindow, "a check shows in the menu, not in a window")
        u.check() // already checking: nothing more
        #expect(await until { u.pending == Self.release })
        #expect(u.state == .idle)
        #expect(u.menuItem == .update("0.3.0-alpha"))
        #expect(!u.wantsWindow)
        #expect(changes >= 2, "the menu's row follows")
        // Clicking it opens the offer.
        u.menuClicked()
        #expect(u.state == .available(Self.release))
        #expect(u.wantsWindow)
        #expect(u.releasesPage?.absoluteString == "https://github.com/o/r/releases")
    }

    @Test func upToDateShowsInTheMenuUntilItCloses() async {
        let (u, _) = make(feed: Self.feed("0.2.1-alpha"))
        u.check()
        #expect(await until { u.state == .upToDate })
        #expect(u.menuItem == .upToDate)
        #expect(!u.wantsWindow)
        u.menuClicked() // checks again
        #expect(u.state == .checking)
        #expect(await until { u.state == .upToDate })
        u.menuClosed()
        #expect(u.state == .idle)
        #expect(u.menuItem == .check)
        u.menuClosed() // nothing to reset
        #expect(u.state == .idle)
    }

    @Test func checkFailsCleanly() async {
        let (u, _) = make(fetchError: UpdateError.noAnswer)
        u.check()
        #expect(await until { if case .checkFailed = u.state { true } else { false } })
        #expect(u.menuItem == .checkFailed(UpdateError.noAnswer.errorDescription!))
        #expect(!u.wantsWindow)
        u.menuClicked() // tries again
        #expect(u.state == .checking)
        #expect(await until { if case .checkFailed = u.state { true } else { false } })
        u.dismiss()
        #expect(u.state == .idle)
        let (bad, _) = make(feed: Data("nonsense".utf8))
        bad.check()
        #expect(await until { if case .checkFailed = bad.state { true } else { false } })
        let (none, _) = make(repository: nil)
        none.check()
        #expect(none.state == .checkFailed("This build has no update source."))
        let (odd, _) = make(repository: "not-a-repo")
        #expect(odd.repository == nil)
    }

    @Test func closingWhileCheckingStopsIt() async {
        let (u, _) = make()
        u.check()
        u.dismiss()
        #expect(u.state == .idle)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(u.state == .idle, "a stopped check never comes back")
        #expect(u.pending == nil)
    }

    // MARK: The offer

    @Test func laterKeepsItInTheMenu() async {
        let (u, _) = make()
        u.check()
        #expect(await available(u))
        var shown = 0
        u.onShow = { shown += 1 }
        u.menuClicked() // the window is already up: brought forward
        #expect(shown == 1)
        u.later()
        #expect(u.state == .idle)
        #expect(u.menuItem == .update("0.3.0-alpha"))
        u.menuClosed()
        #expect(u.menuItem == .update("0.3.0-alpha"), "still offered after the menu closes")
        u.menuClicked()
        #expect(u.state == .available(Self.release), "offered again without asking GitHub")
        u.dismiss() // the close button: Later
        #expect(u.menuItem == .update("0.3.0-alpha"))
    }

    @Test func skipHidesIt() async {
        let (u, defaults) = make()
        u.check()
        #expect(await available(u))
        u.skip()
        #expect(u.state == .idle)
        #expect(defaults.string(forKey: Updater.skippedKey) == "0.3.0-alpha")
        u.menuClosed()
        #expect(u.menuItem == .check)
        // Asked for by hand, it is shown, marked as skipped, until the menu closes.
        u.check()
        #expect(await until { u.pending == Self.release })
        #expect(u.menuItem == .update("0.3.0-alpha"))
        #expect(u.isSkipped(Self.release))
        u.menuClosed()
        #expect(u.menuItem == .check, "a skipped version stays out of the menu")
        u.menuClicked()
        #expect(u.state == .checking)
    }

    @Test func offerActionsNeedAnOffer() {
        let (u, _) = make()
        u.skip()
        u.later()
        u.install()
        u.cancel()
        u.dismiss()
        #expect(u.state == .idle)
        #expect(!u.isWorking)
    }

    // MARK: Installing

    @Test func installsAndReopens() async {
        let steps = FakeSteps(), gate = FakeGate(), box = Box()
        let (u, _) = make(steps: steps, gate: gate, box: box)
        u.check()
        #expect(await available(u))
        u.install()
        #expect(await until { box.relaunched.count == 1 })
        #expect(box.relaunched.first?.path == "/Applications/Unmount Bar.app")
        #expect(steps.replaced.count == 1)
        #expect(gate.isHeld, "nothing starts while the app is replaced")
        #expect(u.isRelaunching)
        #expect(u.state == .installing(Self.release))
        #expect(u.menuItem == .updating("0.3.0-alpha"))
        // Nothing downloaded is left behind, even though the app quits next.
        #expect(steps.folders.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func waitsWhileTheAppIsBusy() async {
        let steps = FakeSteps(), gate = FakeGate(), box = Box()
        gate.isBusy = true
        let (u, _) = make(steps: steps, gate: gate, box: box)
        u.check()
        #expect(await available(u))
        u.install()
        #expect(await until { u.state == .waiting(Self.release) })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(steps.downloads == 0, "nothing starts while a disk is being ejected")
        gate.isBusy = false
        #expect(await until { box.relaunched.count == 1 })
    }

    @Test func busyAgainBeforeTheSwapWaitsAgain() async {
        let steps = FakeSteps(), gate = FakeGate(), box = Box()
        // A disk starts ejecting while the update downloads.
        steps.onDownload = { await MainActor.run { gate.isBusy = true } }
        let (u, _) = make(steps: steps, gate: gate, box: box)
        u.check()
        #expect(await available(u))
        u.install()
        #expect(await until { u.state == .waiting(Self.release) })
        #expect(steps.downloads == 1, "downloaded, then waiting to replace")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(steps.replaced.isEmpty)
        gate.isBusy = false
        #expect(await until { box.relaunched.count == 1 })
    }

    @Test func cancellingTheDownloadLeavesNothing() async {
        let steps = FakeSteps(), box = Box()
        steps.downloadHangs = true
        let (u, _) = make(steps: steps, box: box)
        u.check()
        #expect(await available(u))
        u.install()
        #expect(await until { u.state == .downloading(Self.release, fraction: 0.5) })
        #expect(u.isWorking)
        u.install() // already installing: nothing more
        u.cancel()
        #expect(await until { u.state == .available(Self.release) })
        #expect(await until { !u.isWorking })
        #expect(steps.folders.count == 1)
        #expect(!FileManager.default.fileExists(atPath: steps.folders[0].path), "the partial download is deleted")
        #expect(steps.replaced.isEmpty)
        #expect(box.relaunched.isEmpty)
    }

    @Test func closingTheWindowWhileDownloadingCancels() async {
        let steps = FakeSteps()
        steps.downloadHangs = true
        let (u, _) = make(steps: steps)
        u.check()
        #expect(await available(u))
        u.install()
        #expect(await until { if case .downloading = u.state { true } else { false } })
        u.dismiss()
        #expect(await until { u.state == .available(Self.release) })
    }

    @Test func quittingStopsTheUpdateAndTidiesUp() async {
        let steps = FakeSteps(), box = Box()
        steps.downloadHangs = true
        let (u, _) = make(steps: steps, box: box)
        u.check()
        #expect(await available(u))
        u.install()
        #expect(await until { if case .downloading = u.state { true } else { false } })
        await u.stopForQuit()
        #expect(!u.isWorking)
        #expect(steps.replaced.isEmpty)
        #expect(box.relaunched.isEmpty)
        #expect(steps.folders.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        await make().0.stopForQuit() // nothing under way: returns at once
    }

    @Test func failuresChangeNothing() async {
        for setUp in [{ (s: FakeSteps) in s.replaceable = false },
                      { (s: FakeSteps) in s.downloadError = UpdateError.damaged },
                      { (s: FakeSteps) in s.unpackError = UpdateError.notSigned },
                      { (s: FakeSteps) in s.downloadError = URLError(.notConnectedToInternet) }] {
            let steps = FakeSteps(), gate = FakeGate(), box = Box()
            setUp(steps)
            let (u, _) = make(steps: steps, gate: gate, box: box)
            u.check()
            #expect(await available(u))
            u.install()
            #expect(await until { if case .failed = u.state { true } else { false } })
            #expect(steps.replaced.isEmpty)
            #expect(box.relaunched.isEmpty)
            #expect(!gate.isHeld)
            #expect(steps.folders.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            u.dismiss()
            #expect(u.state == .idle)
        }
    }

    @Test func failedSwapLetsTheAppWorkAgain() async {
        let steps = FakeSteps(), gate = FakeGate(), box = Box()
        steps.replaceError = UpdateError.cannotReplace("/Applications")
        let (u, _) = make(steps: steps, gate: gate, box: box)
        u.check()
        #expect(await available(u))
        u.install()
        #expect(await until { if case .failed = u.state { true } else { false } })
        #expect(!gate.isHeld, "ejecting works again")
        #expect(box.relaunched.isEmpty)
    }

    @Test func coordinatorHoldsWhileReplacing() async {
        let c = EjectCoordinator(services: ScriptedServices(eject: []), mounter: ScriptedMounter())
        #expect(c.hold())
        #expect(c.start(makeDrive()) == nil, "no eject while the app is replaced")
        #expect(c.startMount(makeUnmountedDrive().volumes, of: makeUnmountedDrive()) == nil)
        #expect(c.confirmAndQuit(makeBlocker(5), title: "x") == nil)
        c.release()
        let task = c.start(makeDrive())
        #expect(task != nil)
        #expect(!c.hold(), "busy: no hold")
        _ = await task?.value
    }

    // MARK: The window

    @Test func everyStepHasAView() async {
        let (u, _) = make()
        let states: [Updater.State] = [.idle, .checking, .upToDate, .available(Self.release), .waiting(Self.release),
                                       .downloading(Self.release, fraction: 0.3), .installing(Self.release), .failed("Broken")]
        for state in states {
            u.setStateForPreview(state)
            let host = NSHostingController(rootView: UpdateView(updater: u))
            #expect(host.view.fittingSize.width > 300)
        }
    }

    @Test func windowFollowsTheUpdater() async {
        _ = NSApplication.shared
        let (u, _) = make()
        let window = UpdateWindow(updater: u)
        var closedMenu = 0
        window.willShow = { closedMenu += 1 }
        #expect(!window.isVisible)
        u.check()
        #expect(await until { u.pending != nil })
        #expect(!window.isVisible, "the check stays in the menu")
        u.menuClicked() // the offer
        #expect(await until { window.isVisible })
        #expect(closedMenu == 1)
        #expect(window.window?.isMovableByWindowBackground == true)
        #expect(window.window?.level == .normal, "other windows can cover it")
        u.menuClicked() // brought forward
        #expect(closedMenu == 2)
        #expect(window.windowShouldClose(window.window!) == true) // Later
        #expect(u.state == .idle)
        #expect(await until { !window.isVisible })
        u.setStateForPreview(.installing(Self.release))
        #expect(window.windowShouldClose(window.window!) == false, "no closing while the app is replaced")
        window.window?.orderOut(nil)
    }
}
