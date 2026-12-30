import AppKit
import Observation
import UnmountBarCore

/// The steps of an update, replaceable in tests. The real ones are
/// `UpdateInstaller`'s.
protocol UpdateSteps: Sendable {
    func checkReplaceable(_ target: URL) throws
    func workFolder(next target: URL) throws -> URL
    func download(_ release: AppRelease, into folder: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL
    func unpack(_ image: URL, into folder: URL) async throws -> URL
    func replace(_ target: URL, with app: URL) throws
}

extension UpdateInstaller: UpdateSteps {
    func checkReplaceable(_ target: URL) throws { try Self.checkReplaceable(target) }
    func workFolder(next target: URL) throws -> URL { try Self.workFolder(next: target) }
    func replace(_ target: URL, with app: URL) throws { try Self.replace(target, with: app) }
}

/// What the update waits for: the app has nothing under way (no eject,
/// unmount, mount or question about one), and starts nothing new while the
/// new version is put in place.
@MainActor
protocol UpdateGate: AnyObject {
    var isBusy: Bool { get }
    /// Stops new work from starting; false if something is under way.
    func hold() -> Bool
    func release()
}

/// What the menu shows for updates.
enum UpdateMenuItem: Equatable {
    case check
    case checking
    case upToDate
    case checkFailed(String)
    /// Found earlier and set aside with Later.
    case update(String)
    case updating(String)
}

/// Updates from the project's GitHub releases, only when the user asks:
/// Check for Updates in the menu looks for a newer version; the update's
/// window offers it (install, skip this version, or later), then downloads
/// it, checks it and puts it in place of this app, which reopens.
@MainActor @Observable
final class Updater {
    enum State: Equatable {
        case idle
        /// Checking, and the check's results: shown in the menu's row.
        case checking
        case upToDate
        case checkFailed(String)
        /// The offer, in the window.
        case available(AppRelease)
        /// For the app to finish what it is doing with a disk.
        case waiting(AppRelease)
        case downloading(AppRelease, fraction: Double)
        case installing(AppRelease)
        case failed(String)
    }

    static let skippedKey = "WLSkippedVersion"

    /// "owner/repo"; nil for a build without an update source.
    let repository: String?
    let currentVersion: String
    private(set) var state: State = .idle { didSet { onChange?() } }
    /// Found by a check, or set aside with Later: offered in the menu.
    private(set) var pending: AppRelease? { didSet { onChange?() } }
    /// Just found by a check the user asked for: offered even if skipped
    /// before, until the menu closes.
    private var justFound = false
    /// Something the menu shows changed.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    /// The window should be brought forward.
    @ObservationIgnored var onShow: (@MainActor () -> Void)?

    @ObservationIgnored private let steps: any UpdateSteps
    @ObservationIgnored private let fetch: @Sendable (String) async throws -> Data
    @ObservationIgnored private weak var gate: (any UpdateGate)?
    @ObservationIgnored private let target: URL
    @ObservationIgnored private let relaunch: @MainActor (URL) -> Void
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Which task is current: one that ends after another has started
    /// leaves the newer one alone.
    @ObservationIgnored private var taskNumber = 0

    private func start(_ body: @escaping @MainActor () async -> Void) {
        taskNumber += 1
        let number = taskNumber
        task = Task {
            await body()
            if taskNumber == number { task = nil }
        }
    }
    /// How often a waiting update looks again whether the app is free.
    @ObservationIgnored var waitInterval: Duration = .milliseconds(300)
    /// Quitting: whatever is under way stops, and the app doesn't reopen.
    @ObservationIgnored private var quitting = false
    /// The new version is in place and this one is about to quit for it.
    private(set) var isRelaunching = false

    /// Something is under way that quitting must wait for.
    var isWorking: Bool { task != nil }

    init(repository: String?, currentVersion: String, gate: any UpdateGate,
         steps: any UpdateSteps, fetch: @escaping @Sendable (String) async throws -> Data = { try await ReleaseFeed.fetch($0) },
         target: URL = Bundle.main.bundleURL, relaunch: @escaping @MainActor (URL) -> Void = Updater.relaunch,
         defaults: UserDefaults = .standard) {
        self.repository = repository.flatMap { $0.split(separator: "/").count == 2 ? $0 : nil }
        self.currentVersion = currentVersion
        self.gate = gate
        self.steps = steps
        self.fetch = fetch
        self.target = target
        self.relaunch = relaunch
        self.defaults = defaults
    }

    /// The update source and version this app was built with. Only a
    /// build signed with a Developer ID updates itself: the new version
    /// must come from the same team, which an ad hoc build cannot check.
    static func live(gate: any UpdateGate, bundle: Bundle = .main) -> Updater {
        let id = bundle.bundleIdentifier ?? "io.github.milka713.UnmountBar"
        let team = UpdateInstaller.runningTeamIdentifier()
        return Updater(repository: team == nil ? nil : bundle.object(forInfoDictionaryKey: "WLUpdateRepository") as? String,
                       currentVersion: bundle.object(forInfoDictionaryKey: "WLVersion") as? String
                           ?? bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
                       gate: gate,
                       steps: UpdateInstaller(bundleIdentifier: id,
                                              requirement: UpdateInstaller.requirement(team: team ?? "", bundleIdentifier: id)))
    }

    /// For tests and previews: the updater shown in a given state.
    func setStateForPreview(_ state: State) { self.state = state }

    var skippedVersion: String? { defaults.string(forKey: Self.skippedKey) }

    func isSkipped(_ release: AppRelease) -> Bool { skippedVersion == release.version }

    var releasesPage: URL? {
        repository.flatMap { URL(string: "https://github.com/\($0)/releases") }
    }

    /// Whether the update's window has something to show: the offer, the
    /// download and install, or why they failed. A check shows in the menu.
    var wantsWindow: Bool {
        switch state {
        case .idle, .checking, .upToDate, .checkFailed: false
        case .available, .waiting, .downloading, .installing, .failed: true
        }
    }

    var menuItem: UpdateMenuItem {
        switch state {
        case .checking: .checking
        case .upToDate: .upToDate
        case .checkFailed(let message): .checkFailed(message)
        case .waiting(let r), .downloading(let r, _), .installing(let r): .updating(r.version)
        case .idle, .available, .failed:
            pending.map { isSkipped($0) && !justFound ? .check : .update($0.version) } ?? .check
        }
    }

    /// The menu's update row.
    func menuClicked() {
        switch state {
        case .idle:
            if let pending, !isSkipped(pending) || justFound {
                state = .available(pending)
            } else {
                check()
            }
        case .upToDate, .checkFailed:
            check()
        case .failed:
            onShow?()
        case .checking, .available, .waiting, .downloading, .installing:
            onShow?()
        }
    }

    /// The menu closed: a check's result has been seen.
    func menuClosed() {
        justFound = false
        switch state {
        case .upToDate, .checkFailed: state = .idle
        default: onChange?()
        }
    }

    // MARK: Checking

    func check() {
        switch state {
        case .checking, .waiting, .downloading, .installing: return
        default: break
        }
        guard let repository else {
            state = .checkFailed(String(localized: "This build has no update source.", bundle: .app))
            return
        }
        state = .checking
        let fetch = fetch, current = currentVersion
        start { [self] in
            do {
                let data = try await fetch(repository)
                let newest = try ReleaseFeed.newest(in: data, includePrereleases: Versions.isPrerelease(current))
                guard !Task.isCancelled else { return }
                if let newest, Versions.isNewer(newest.version, than: current) {
                    justFound = true
                    pending = newest
                    state = .idle
                } else {
                    pending = nil
                    state = .upToDate
                }
            } catch {
                guard !Task.isCancelled else { return }
                state = .checkFailed((error as? UpdateError ?? .noAnswer).localizedDescription)
            }
        }
    }

    // MARK: The offer

    /// Not this version: it is no longer offered in the menu.
    func skip() {
        guard case .available(let r) = state else { return }
        defaults.set(r.version, forKey: Self.skippedKey)
        pending = nil
        state = .idle
    }

    /// Not now: offered in the menu until installed or skipped.
    func later() {
        guard case .available(let r) = state else { return }
        pending = r
        state = .idle
    }

    /// The window was closed.
    func dismiss() {
        switch state {
        case .available: later()
        case .checking:
            task?.cancel()
            state = .idle
        case .waiting, .downloading:
            cancel()
        case .upToDate, .checkFailed, .failed:
            state = .idle
        case .idle, .installing:
            break
        }
    }

    /// Stops a download or a wait; nothing has changed yet.
    func cancel() {
        switch state {
        case .waiting, .downloading: task?.cancel()
        default: break
        }
    }

    // MARK: Installing

    func install() {
        guard case .available(let release) = state, task == nil else { return }
        start { [self] in await perform(release) }
    }

    /// Before the app quits: a check or download stops, an install stops
    /// before it replaces anything (or, if the app was already replaced, the
    /// old one just quits), and what was downloaded is deleted.
    func stopForQuit() async {
        quitting = true
        task?.cancel()
        await task?.value
    }

    /// Downloads, checks, waits for the app to be free, replaces it and
    /// reopens it. Whatever happens, the download's folder is deleted:
    ///
    /// - Stopped while downloading: URLSession deletes the part it has
    ///   (it lives in its own temporary file until complete), and the
    ///   download's folder goes with whatever it holds.
    /// - The new version goes in place with one atomic swap on the same
    ///   volume: the app is either the old one or the new one, never half
    ///   of each, even if the Mac loses power at that moment.
    /// - Until that swap, nothing outside the download's folder has changed.
    private func perform(_ release: AppRelease) async {
        var held = false
        var folder: URL?
        func cleanUp() {
            if let folder { try? FileManager.default.removeItem(at: folder) }
            folder = nil
        }
        defer { cleanUp() }
        do {
            try steps.checkReplaceable(target)
            // Nothing starts while a disk is being ejected or mounted.
            try await waitUntilFree(release)
            state = .downloading(release, fraction: 0)
            let work = try steps.workFolder(next: target)
            folder = work
            let image = try await steps.download(release, into: work) { fraction in
                Task { @MainActor [weak self] in
                    guard let self, case .downloading(let r, _) = self.state, r == release else { return }
                    self.state = .downloading(release, fraction: fraction)
                }
            }
            try Task.checkCancellation()
            state = .installing(release)
            let app = try await steps.unpack(image, into: work)
            try Task.checkCancellation()
            // Free again, and kept free while the app is replaced.
            while !(gate?.hold() ?? true) {
                state = .waiting(release)
                try await Task.sleep(for: waitInterval)
            }
            held = true
            try Task.checkCancellation()
            state = .installing(release)
            try steps.replace(target, with: app)
            pending = nil
            // Quitting never returns: tidied up first.
            cleanUp()
            if !quitting {
                isRelaunching = true
                relaunch(target)
            }
        } catch {
            if held { gate?.release() }
            if Task.isCancelled || error is CancellationError {
                state = .available(release)
            } else {
                state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    private func waitUntilFree(_ release: AppRelease) async throws {
        while gate?.isBusy == true {
            state = .waiting(release)
            try await Task.sleep(for: waitInterval)
        }
    }

    /// Waits for this process to end, then opens the new version. If that
    /// helper can't start, the new version is opened first and this one
    /// quits after it; if neither works, this one keeps running rather
    /// than leave the user with no app at all.
    static func relaunch(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
                       "sh", String(ProcessInfo.processInfo.processIdentifier), app.path]
        do {
            try p.run()
            NSApp.terminate(nil)
        } catch {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: app, configuration: configuration) { opened, _ in
                guard opened != nil else { return }
                Task { @MainActor in NSApp.terminate(nil) }
            }
        }
    }
}

extension EjectCoordinator: UpdateGate {}
