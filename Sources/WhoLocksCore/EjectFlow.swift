import Foundation

/// What the user chose when a disk could not be ejected.
public enum BlockedChoice: Sendable, Equatable {
    /// Quit the programs gently and eject.
    case quitAndEject
    /// Force-quit the programs that did not quit, and eject.
    case forceQuitAndEject
    /// Unmount with files still open. Unsaved data may be lost.
    case ejectAnyway
    /// Try the eject again as it is.
    case retry
    case cancel
}

/// Why the user is being asked.
public enum BlockedStage: Sendable, Equatable {
    /// Programs hold the disk; none has been asked to quit yet.
    case blocked
    /// They were asked to quit, and some are still there.
    case stillRunning
    /// The disk is busy, but no process could be found (another user's,
    /// which only an administrator can see).
    case unknownBlocker
}

public struct BlockedContext: Sendable, Equatable {
    public let drive: Drive
    public let stage: BlockedStage
    public let blockers: [Blocker]
    public let dissenter: pid_t?
}

public enum FlowOutcome: Sendable, Equatable {
    case ejected
    case cancelled
    case failed(message: String?)
}

/// What the flow needs from the system. The real one is `SystemEjectServices`;
/// tests use their own.
@MainActor
public protocol EjectServices {
    func eject(_ drive: Drive, force: Bool) async -> EjectResult
    func scan(_ drive: Drive, dissenter: pid_t?) async -> [Blocker]
    func terminate(_ blockers: [Blocker]) async -> Terminator.Outcome
    func forceQuit(_ blockers: [Blocker]) async -> Terminator.Outcome
    func pause(_ duration: Duration) async
}

/// Ejecting a drive from the first try to the last resort:
/// 1. Eject. Spotlight and other services often let go within a moment of
///    being told the disk is leaving, so a busy disk is tried twice more,
///    a second apart.
/// 2. Still busy: find who holds it and ask the user.
/// 3. Do what the user chose (quit them, force-quit them, or force the
///    unmount), then eject again, and ask again if it is still held.
@MainActor
public final class EjectFlow {
    public typealias Decide = @MainActor (BlockedContext) async -> BlockedChoice

    private let services: EjectServices
    private let decide: Decide
    /// Delays between the quick retries of a busy disk.
    public var retryDelays: [Duration] = [.seconds(1), .seconds(1)]

    public init(services: EjectServices, decide: @escaping Decide) {
        self.services = services
        self.decide = decide
    }

    public func run(_ drive: Drive) async -> FlowOutcome {
        var result = await ejectRetrying(drive)
        var askedToQuit = false
        while true {
            switch result {
            case .ejected:
                return .ejected
            case .failed(_, let message):
                return .failed(message: message)
            case .busy(let dissenter):
                let blockers = await services.scan(drive, dissenter: dissenter)
                let stage: BlockedStage = blockers.isEmpty ? .unknownBlocker : askedToQuit ? .stillRunning : .blocked
                let choice = await decide(BlockedContext(drive: drive, stage: stage, blockers: blockers, dissenter: dissenter))
                switch choice {
                case .cancel:
                    return .cancelled
                case .retry:
                    result = await services.eject(drive, force: false)
                case .quitAndEject, .forceQuitAndEject:
                    let targets = blockers.filter { ProcessCatalog.mayTerminate(name: $0.name, pid: $0.pid) }
                    let outcome = choice == .quitAndEject
                        ? await services.terminate(targets)
                        : await services.forceQuit(targets)
                    // A cancelled password prompt: back to the question.
                    if outcome == .cancelled { continue }
                    askedToQuit = true
                    result = await ejectRetrying(drive)
                case .ejectAnyway:
                    result = await services.eject(drive, force: true)
                }
            }
        }
    }

    private func ejectRetrying(_ drive: Drive) async -> EjectResult {
        var result = await services.eject(drive, force: false)
        for delay in retryDelays {
            guard case .busy = result else { break }
            await services.pause(delay)
            result = await services.eject(drive, force: false)
        }
        return result
    }
}

/// The flow's services on the real system.
@MainActor
public struct SystemEjectServices: EjectServices {
    private let ejector: Ejector

    public init(ejector: Ejector) {
        self.ejector = ejector
    }

    public func eject(_ drive: Drive, force: Bool) async -> EjectResult {
        if force { sync() }
        return await ejector.eject(drive, force: force)
    }

    public func scan(_ drive: Drive, dissenter: pid_t?) async -> [Blocker] {
        await BlockerScanner.scanInBackground(mountPaths: drive.volumes.map(\.mountPath), dissenter: dissenter)
    }

    public func terminate(_ blockers: [Blocker]) async -> Terminator.Outcome {
        await Terminator.terminate(blockers)
    }

    public func forceQuit(_ blockers: [Blocker]) async -> Terminator.Outcome {
        await Terminator.forceQuit(blockers)
    }

    public func pause(_ duration: Duration) async {
        try? await Task.sleep(for: duration)
    }
}

extension BlockerScanner {
    /// `scan` off the main thread: it takes a few hundred milliseconds on a
    /// busy Mac.
    public static func scanInBackground(mountPaths: [String], dissenter: pid_t? = nil) async -> [Blocker] {
        await Task.detached(priority: .userInitiated) {
            scan(mountPaths: mountPaths, dissenter: dissenter)
        }.value
    }
}
