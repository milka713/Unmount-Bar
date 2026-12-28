import AppKit
import Darwin
import Foundation

/// Ends the processes holding a disk, gently first:
/// - an app is asked to quit, as with ⌘Q, so it can offer to save;
/// - Time Machine's backup is stopped with `tmutil stopbackup`;
/// - any other process gets SIGTERM (a shell SIGHUP, as when its Terminal
///   window closes), which lets it close its files.
/// SIGKILL is sent only by `forceQuit`, on the user's explicit request.
///
/// Another user's process (root's: Spotlight, Time Machine) can be signalled
/// only by an administrator: macOS asks for the password once for all of them.
@MainActor
public enum Terminator {
    public enum Outcome: Sendable, Equatable {
        /// Every process ended.
        case done
        /// These are still running after the wait.
        case remaining([pid_t])
        /// The user cancelled the administrator password prompt.
        case cancelled
    }

    /// What ending a process does on the system, replaceable in tests.
    public struct System: Sendable {
        /// Asks the app with this PID to quit, as with ⌘Q. False if the
        /// process is not an app with a user interface.
        public var quitApp: @MainActor @Sendable (pid_t) -> Bool
        /// Sends a signal; 0 or the errno.
        public var signal: @Sendable (pid_t, Int32) -> Int32
        /// Runs a tool: its exit status and standard error.
        public var run: @Sendable (String, [String]) async -> (status: Int32, error: String)

        public init(quitApp: @escaping @MainActor @Sendable (pid_t) -> Bool,
                    signal: @escaping @Sendable (pid_t, Int32) -> Int32,
                    run: @escaping @Sendable (String, [String]) async -> (status: Int32, error: String)) {
            self.quitApp = quitApp
            self.signal = signal
            self.run = run
        }

        public static let live = System(
            quitApp: { pid in
                guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy != .prohibited
                else { return false }
                app.terminate()
                return true
            },
            signal: { pid, sig in kill(pid, sig) == 0 ? 0 : errno },
            run: { tool, arguments in await Terminator.run(tool, arguments) })
    }

    public static func terminate(_ blockers: [Blocker], wait: Duration = .seconds(8),
                                 system: System = .live) async -> Outcome {
        await end(blockers, force: false, wait: wait, system: system)
    }

    public static func forceQuit(_ blockers: [Blocker], wait: Duration = .seconds(3),
                                 system: System = .live) async -> Outcome {
        await end(blockers, force: true, wait: wait, system: system)
    }

    private static func end(_ blockers: [Blocker], force: Bool, wait: Duration, system: System) async -> Outcome {
        let targets = blockers.filter { ProcessCatalog.mayTerminate(name: $0.name, pid: $0.pid) && stillSame($0) }
        var privileged: [pid_t] = []
        var stopBackup = false
        for b in targets {
            let role = ProcessCatalog.role(of: b.name, pid: b.pid)
            if !force, system.quitApp(b.pid) { continue }
            if !force, role == .timeMachine {
                stopBackup = true
                continue
            }
            let signal = force ? SIGKILL : (role == .shell ? SIGHUP : SIGTERM)
            if system.signal(b.pid, signal) == EPERM {
                privileged.append(b.pid)
            }
        }
        if stopBackup {
            _ = await system.run("/usr/bin/tmutil", ["stopbackup"])
        }
        if !privileged.isEmpty {
            let result = await system.run("/usr/bin/osascript", ["-e", adminScript(force: force, pids: privileged)])
            if adminCancelled(status: result.status, error: result.error) { return .cancelled }
        }
        // Wait for them to go, checking a few times a second.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: wait)
        var alive = targets.map(\.pid).filter(BlockerScanner.isAlive)
        while !alive.isEmpty, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
            alive = alive.filter(BlockerScanner.isAlive)
        }
        return alive.isEmpty ? .done : .remaining(alive)
    }

    /// The PID still belongs to the same program: a process that ended and
    /// whose number was reused must not be signalled.
    static func stillSame(_ b: Blocker) -> Bool {
        guard let path = b.path else { return BlockerScanner.isAlive(b.pid) }
        return BlockerScanner.executablePath(b.pid) == path
    }

    /// The AppleScript that signals other users' processes as root, after
    /// macOS's own administrator prompt. Run by osascript in its own process,
    /// so nothing here waits on it. A process that ended meanwhile is no error.
    static func adminScript(force: Bool, pids: [pid_t]) -> String {
        let list = pids.map(String.init).joined(separator: " ")
        return "do shell script \"/bin/kill -\(force ? "KILL" : "TERM") \(list) 2>/dev/null; exit 0\" with administrator privileges"
    }

    /// osascript failed with "User canceled" (-128).
    static func adminCancelled(status: Int32, error: String) -> Bool {
        status != 0 && error.contains("-128")
    }

    static func run(_ tool: String, _ arguments: [String]) async -> (status: Int32, error: String) {
        let p = Process()
        let errors = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errors
        do { try p.run() } catch { return (-1, "\(error)") }
        // Read to the end while it runs (a full pipe would stop it), then
        // collect its status; off the main thread, which never waits.
        return await withCheckedContinuation { (continuation: CheckedContinuation<(status: Int32, error: String), Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let data = errors.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                continuation.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }
}
