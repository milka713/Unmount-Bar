import Foundation
import Testing
@testable import UnmountBarCore

/// Services that replay scripted answers and record what was asked.
@MainActor
final class FakeServices: EjectServices {
    var ejectResults: [EjectResult]
    var scans: [[Blocker]]
    var terminateOutcome: Terminator.Outcome = .done
    var forceOutcome: Terminator.Outcome = .done

    private(set) var ejects: [Bool] = []
    private(set) var terminated: [[pid_t]] = []
    private(set) var forced: [[pid_t]] = []
    private(set) var pauses: [Duration] = []
    private(set) var scannedWith: [pid_t?] = []

    init(eject: [EjectResult], scans: [[Blocker]] = []) {
        ejectResults = eject
        self.scans = scans
    }

    private(set) var actions: [DriveAction] = []

    func perform(_ action: DriveAction, on drive: Drive, force: Bool) async -> EjectResult {
        actions.append(action)
        ejects.append(force)
        return ejectResults.isEmpty ? .ejected : ejectResults.removeFirst()
    }

    func scan(_ drive: Drive, dissenter: pid_t?) async -> [Blocker] {
        scannedWith.append(dissenter)
        return scans.isEmpty ? [] : scans.removeFirst()
    }

    func terminate(_ blockers: [Blocker]) async -> Terminator.Outcome {
        terminated.append(blockers.map(\.pid))
        return terminateOutcome
    }

    func forceQuit(_ blockers: [Blocker]) async -> Terminator.Outcome {
        forced.append(blockers.map(\.pid))
        return forceOutcome
    }

    func pause(_ duration: Duration) async { pauses.append(duration) }
}

func blocker(_ pid: pid_t, _ name: String = "Preview", privileged: Bool = false, writing: Bool = false) -> Blocker {
    Blocker(pid: pid, name: name, path: "/Applications/\(name).app/Contents/MacOS/\(name)", isPrivileged: privileged,
            files: writing ? [OpenFile(path: "/Volumes/X/a.mov", isWritable: true)] : [],
            hasWorkingDirectory: false, isDissenter: false)
}

let sampleDrive = Drive(id: "disk9", model: "WD Elements", kind: .usb, isEjectable: true, volumes: [
    VolumeInfo(bsdName: "disk9s1", name: "Photos", mountPath: "/Volumes/Photos", format: "ExFAT",
               totalBytes: 2_000_000_000_000, availableBytes: 1_200_000_000_000, isReadOnly: false),
])

@MainActor
@Suite("Eject flow")
struct EjectFlowTests {
    /// Records the questions and answers them from a script.
    final class Asker {
        var answers: [BlockedChoice]
        var asked: [BlockedContext] = []
        init(_ answers: [BlockedChoice]) { self.answers = answers }
        func decide(_ c: BlockedContext) -> BlockedChoice {
            asked.append(c)
            return answers.isEmpty ? .cancel : answers.removeFirst()
        }
    }

    func flow(_ s: FakeServices, _ a: Asker) -> EjectFlow {
        EjectFlow(services: s) { a.decide($0) }
    }

    @Test func ejectsOnFirstTry() async {
        let s = FakeServices(eject: [.ejected])
        let a = Asker([])
        #expect(await flow(s, a).run(sampleDrive) == .ejected)
        #expect(s.ejects == [false])
        #expect(a.asked.isEmpty)
        #expect(s.pauses.isEmpty)
    }

    @Test func busyDiskIsRetriedBeforeAsking() async {
        let s = FakeServices(eject: [.busy(dissenter: 5), .busy(dissenter: 5), .ejected])
        let a = Asker([])
        #expect(await flow(s, a).run(sampleDrive) == .ejected)
        #expect(s.ejects == [false, false, false])
        #expect(s.pauses == [.seconds(1), .seconds(1)])
        #expect(a.asked.isEmpty)
    }

    @Test func failureIsReported() async {
        let s = FakeServices(eject: [.failed(status: 1, message: "gone")])
        #expect(await flow(s, Asker([])).run(sampleDrive) == .failed(message: "gone"))
        #expect(s.pauses.isEmpty)
    }

    @Test func cancelStops() async {
        let s = FakeServices(eject: [.busy(dissenter: 42), .busy(dissenter: 42), .busy(dissenter: 42)],
                             scans: [[blocker(42)]])
        let a = Asker([.cancel])
        #expect(await flow(s, a).run(sampleDrive) == .cancelled)
        #expect(a.asked.count == 1)
        #expect(a.asked[0].stage == .blocked)
        #expect(a.asked[0].dissenter == 42)
        #expect(a.asked[0].blockers.map(\.pid) == [42])
        #expect(s.scannedWith == [42])
        #expect(s.terminated.isEmpty)
    }

    @Test func quitThenEject() async {
        let busy = EjectResult.busy(dissenter: nil)
        let s = FakeServices(eject: [busy, busy, busy, .ejected],
                             scans: [[blocker(10), blocker(1, "launchd"), blocker(11, "Finder")]])
        let a = Asker([.quitAndEject])
        #expect(await flow(s, a).run(sampleDrive) == .ejected)
        // Protected processes are never sent to be ended.
        #expect(s.terminated == [[10]])
        #expect(s.ejects == [false, false, false, false])
    }

    @Test func stillRunningAfterQuitAsksAgainThenForceQuits() async {
        let busy = EjectResult.busy(dissenter: nil)
        let s = FakeServices(eject: [busy, busy, busy, busy, busy, busy, .ejected],
                             scans: [[blocker(10)], [blocker(10)]])
        s.terminateOutcome = .remaining([10])
        let a = Asker([.quitAndEject, .forceQuitAndEject])
        #expect(await flow(s, a).run(sampleDrive) == .ejected)
        #expect(a.asked.map(\.stage) == [.blocked, .stillRunning])
        #expect(s.terminated == [[10]])
        #expect(s.forced == [[10]])
    }

    @Test func cancelledPasswordPromptAsksAgain() async {
        let busy = EjectResult.busy(dissenter: nil)
        let s = FakeServices(eject: [busy, busy, busy], scans: [[blocker(10, privileged: true)], [blocker(10, privileged: true)]])
        s.terminateOutcome = .cancelled
        let a = Asker([.quitAndEject, .cancel])
        #expect(await flow(s, a).run(sampleDrive) == .cancelled)
        #expect(a.asked.map(\.stage) == [.blocked, .blocked])
        #expect(s.ejects.count == 3)
    }

    @Test func unknownBlockerThenRetry() async {
        let busy = EjectResult.busy(dissenter: nil)
        let s = FakeServices(eject: [busy, busy, busy, .ejected], scans: [[]])
        let a = Asker([.retry])
        #expect(await flow(s, a).run(sampleDrive) == .ejected)
        #expect(a.asked.map(\.stage) == [.unknownBlocker])
        #expect(s.ejects == [false, false, false, false])
    }

    @Test func ejectAnywayForces() async {
        let busy = EjectResult.busy(dissenter: nil)
        let s = FakeServices(eject: [busy, busy, busy, .ejected], scans: [[]])
        let a = Asker([.ejectAnyway])
        #expect(await flow(s, a).run(sampleDrive) == .ejected)
        #expect(s.ejects == [false, false, false, true])
    }

    @Test func forcedEjectCanStillFail() async {
        let busy = EjectResult.busy(dissenter: nil)
        let s = FakeServices(eject: [busy, busy, busy, .failed(status: 9, message: nil)], scans: [[]])
        #expect(await flow(s, Asker([.ejectAnyway])).run(sampleDrive) == .failed(message: nil))
    }

    @Test func customRetryDelays() async {
        let busy = EjectResult.busy(dissenter: nil)
        let s = FakeServices(eject: [busy, .ejected])
        let f = flow(s, Asker([]))
        f.retryDelays = [.milliseconds(5), .milliseconds(5), .milliseconds(5)]
        #expect(await f.run(sampleDrive) == .ejected)
        #expect(s.pauses == [.milliseconds(5)])
    }

    @Test func noRetriesWhenDisabled() async {
        let busy = EjectResult.busy(dissenter: nil)
        let s = FakeServices(eject: [busy], scans: [[]])
        let f = flow(s, Asker([.cancel]))
        f.retryDelays = []
        #expect(await f.run(sampleDrive) == .cancelled)
        #expect(s.ejects == [false])
    }
}
