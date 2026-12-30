import DiskArbitration
import Foundation
import Testing
@testable import UnmountBarCore

/// Against real disk images: attach, hold, scan, eject.
@MainActor
@Suite("System", .serialized, .timeLimit(.minutes(1)))
struct SystemTests {
    // MARK: Scanner

    @Test func scannerFindsWorkingDirectoryAndWriters() throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        let cwd = try disk.hold("cd '\(disk.mountPath)' && exec sleep 60")
        let writer = try disk.hold("exec 3>'\(disk.mountPath)/out.txt'; exec sleep 60")
        let reader = try disk.hold("echo hi > '\(disk.mountPath)/in.txt'; exec 4<'\(disk.mountPath)/in.txt'; exec sleep 60")

        let mixed = try disk.hold("echo a > '\(disk.mountPath)/r.txt'; exec 5<'\(disk.mountPath)/r.txt' 6>'\(disk.mountPath)/w.txt'; exec sleep 60")

        let found = BlockerScanner.scan(mountPaths: [disk.mountPath])
        let byPID = Dictionary(uniqueKeysWithValues: found.map { ($0.pid, $0) })

        let c = try #require(byPID[cwd.processIdentifier])
        #expect(c.hasWorkingDirectory)
        #expect(!c.isPrivileged)
        #expect(c.name == "sleep")

        let w = try #require(byPID[writer.processIdentifier])
        #expect(w.isWriting)
        #expect(w.files.first?.path.hasSuffix("/out.txt") == true)

        let r = try #require(byPID[reader.processIdentifier])
        #expect(!r.isWriting)
        #expect(r.files.contains { $0.path.hasSuffix("/in.txt") })
        // A file being written is listed before one being read.
        let m = try #require(byPID[mixed.processIdentifier])
        #expect(m.files.map { ($0.path as NSString).lastPathComponent } == ["w.txt", "r.txt"])
        // Writers come first.
        #expect(found.first?.isWriting == true)
        #expect(!found.contains { $0.pid == getpid() })
    }

    @Test func scannerIgnoresWatchersAndFreeDisks() throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        // A watcher opened with O_EVTONLY (as Finder and FSEvents do) does
        // not block an unmount and is not reported.
        try disk.hold("exec python3 -c \"import os,time; os.open('\(disk.mountPath)', 0x8000); time.sleep(60)\" 2>/dev/null || exec sleep 60")
        let found = BlockerScanner.scan(mountPaths: [disk.mountPath])
        #expect(found.allSatisfy { $0.name != "python3" && !$0.name.hasPrefix("Python") })
        #expect(BlockerScanner.scan(mountPaths: ["/no/such/volume"]).isEmpty)
    }

    @Test func dissenterIsAddedAndFirst() throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        let holder = try disk.hold("cd '\(disk.mountPath)' && exec sleep 60")
        let other = try disk.hold("exec sleep 60") // not on the disk
        let found = BlockerScanner.scan(mountPaths: [disk.mountPath], dissenter: other.processIdentifier)
        #expect(found.first?.pid == other.processIdentifier)
        #expect(found.first?.isDissenter == true)
        #expect(found.contains { $0.pid == holder.processIdentifier && !$0.isDissenter })
    }

    @Test func processInfo() throws {
        #expect(BlockerScanner.describe(pid: 999_999, device: nil, isDissenter: false) == nil)
        #expect(BlockerScanner.isAlive(getpid()))
        #expect(!BlockerScanner.isAlive(999_999))
        // launchd: root's, so readable only in part.
        let launchd = try #require(BlockerScanner.describe(pid: 1, device: nil, isDissenter: false))
        #expect(launchd.isPrivileged)
        #expect(launchd.files.isEmpty)
        #expect(BlockerScanner.executablePath(getpid()) != nil)
        #expect(BlockerScanner.string(fromTuple: (CChar(65), CChar(66), CChar(0), CChar(67))) == "AB")
        #expect(BlockerScanner.displayName(executable: "/bin/zsh", short: "z") == "zsh")
        #expect(BlockerScanner.displayName(executable: "", short: "z") == "z")
    }

    @Test func backgroundScan() async throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        let holder = try disk.hold("cd '\(disk.mountPath)' && exec sleep 60")
        let found = await BlockerScanner.scanInBackground(mountPaths: [disk.mountPath])
        #expect(found.contains { $0.pid == holder.processIdentifier })
    }

    // MARK: Catalog

    @Test func catalogListsDiskImages() throws {
        let session = DASessionCreate(kCFAllocatorDefault)!
        let hfs = try TestDisk(.hfs, browsable: true)
        defer { hfs.detach() }
        let apfs = try TestDisk(.apfs, browsable: true)
        defer { apfs.detach() }
        let hidden = try TestDisk(.hfs, browsable: false)
        defer { hidden.detach() }

        let drives = DriveCatalog.snapshot(session: session)
        let h = try #require(drives.first { $0.displayName == hfs.name })
        #expect(h.kind == .diskImage)
        #expect(h.id == hfs.physical)
        #expect(h.isEjectable)
        #expect(h.volumes.first?.mountPath == hfs.mountPath)
        #expect(h.volumes.first?.totalBytes ?? 0 > 0)
        #expect(h.volumes.first?.format?.isEmpty == false)

        // APFS: grouped under the physical disk, not the synthesized container.
        let a = try #require(drives.first { $0.displayName == apfs.name })
        #expect(a.id == apfs.physical)
        #expect(apfs.entries.count > 2)

        // -nobrowse volumes are not shown, nor is the startup disk.
        #expect(!drives.contains { $0.displayName == hidden.name })
        #expect(!drives.contains { $0.volumes.contains { $0.mountPath == "/" } })
    }

    @Test func physicalDiskLookup() throws {
        let session = DASessionCreate(kCFAllocatorDefault)!
        let apfs = try TestDisk(.apfs)
        defer { apfs.detach() }
        let disk = try #require(DADiskCreateFromVolumePath(kCFAllocatorDefault, session,
                                                           URL(fileURLWithPath: apfs.mountPath) as CFURL))
        #expect(PhysicalDisk.wholeBSDName(for: disk) == apfs.physical)
        #expect(PhysicalDisk.isEjectable(apfs.physical, session: session) == true)
        #expect(PhysicalDisk.isEjectable("disk999", session: session) == nil)
    }

    // MARK: Ejector

    @Test(arguments: [TestDisk.FileSystem.hfs, .apfs, .exfat, .fat])
    func ejectsFreeDisk(_ fs: TestDisk.FileSystem) async throws {
        let disk = try TestDisk(fs)
        defer { disk.detach() }
        let ejector = Ejector()
        #expect(await ejector.eject(disk.drive) == .ejected)
        #expect(await eventually { !disk.isAttached })
    }

    @Test func busyDiskNamesDissenter() async throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        let holder = try disk.hold("cd '\(disk.mountPath)' && exec sleep 60")
        let ejector = Ejector()
        #expect(await ejector.eject(disk.drive) == .busy(dissenter: holder.processIdentifier))
        #expect(disk.isMounted)
        #expect(disk.isAttached)
    }

    @Test func forcedEjectSucceedsWhileHeld() async throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        try disk.hold("cd '\(disk.mountPath)' && exec sleep 60")
        let ejector = Ejector()
        #expect(await ejector.eject(disk.drive, force: true) == .ejected)
        #expect(await eventually { !disk.isAttached })
    }

    @Test func alreadyUnmountedVolumeCountsAsDone() async throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        try TestDisk.run("/usr/sbin/diskutil", ["unmount", disk.mountPath])
        let ejector = Ejector()
        #expect(await ejector.eject(disk.drive) == .ejected)
        #expect(await ejector.eject(disk.drive, force: true) == .ejected || !disk.isAttached)
    }

    /// Most external SSDs and hard disks say their medium isn't ejectable;
    /// the device is ejected all the same, as Finder does.
    @Test func fixedMediumIsStillEjected() async throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        let d = disk.drive
        let fixed = Drive(id: d.id, model: nil, kind: .diskImage, isEjectable: false, volumes: d.volumes)
        #expect(await Ejector().eject(fixed) == .ejected)
        #expect(!disk.isMounted)
        for _ in 0..<100 where disk.isAttached { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!disk.isAttached)
    }

    @Test func mountPointCheck() {
        #expect(Ejector.isMountPoint("/"))
        #expect(!Ejector.isMountPoint("/usr/bin"))
        #expect(!Ejector.isMountPoint("/no/such/path"))
    }

    // MARK: Whole flow on a real disk

    @Test func flowQuitsHolderAndEjects() async throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        let holder = try disk.hold("cd '\(disk.mountPath)' && exec sleep 60")
        let services = SystemEjectServices(ejector: Ejector())
        var asked: [BlockedContext] = []
        let flow = EjectFlow(services: services) { context in
            asked.append(context)
            return .quitAndEject
        }
        flow.retryDelays = [.milliseconds(200)]
        #expect(await flow.run(disk.drive) == .ejected)
        #expect(asked.count == 1)
        #expect(asked.first?.blockers.contains { $0.pid == holder.processIdentifier } == true)
        #expect(!holder.isRunning)
        #expect(await eventually { !disk.isAttached })
    }

    @Test func flowForcedEject() async throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        try disk.hold("cd '\(disk.mountPath)' && exec sleep 60")
        let services = SystemEjectServices(ejector: Ejector())
        let flow = EjectFlow(services: services) { _ in .ejectAnyway }
        flow.retryDelays = []
        #expect(await flow.run(disk.drive) == .ejected)
        await services.pause(.milliseconds(1))
    }

    // MARK: Monitor

    @Test func monitorFollowsAttachAndDetach() async throws {
        let monitor = VolumeMonitor()
        var changes = 0
        monitor.onChange = { changes += 1 }
        monitor.start()
        let disk = try TestDisk(.hfs, browsable: true)
        defer { disk.detach() }
        #expect(await eventually { monitor.drives.contains { $0.displayName == disk.name } })
        #expect(changes > 0)
        disk.detach()
        #expect(await eventually { !monitor.drives.contains { $0.displayName == disk.name } })
        let before = changes
        await monitor.refresh().value // nothing changed: no call
        #expect(changes == before)
    }

    /// A read that hangs (a network share whose server is gone) never
    /// holds up the main thread, and events during a read bring exactly
    /// one more read after it.
    @Test func slowReadNeverBlocksTheMainThread() async {
        final class Reads: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            let gate = DispatchSemaphore(value: 0)
        }
        let reads = Reads()
        let drive = Drive(id: "disk9", model: nil, kind: .usb, isEjectable: true, volumes: [])
        let monitor = VolumeMonitor(read: {
            reads.lock.withLock { reads.count += 1 }
            reads.gate.wait()
            return [drive]
        })
        let first = monitor.refresh()
        let clock = ContinuousClock()
        let started = clock.now
        try? await Task.sleep(for: .milliseconds(100))
        #expect(started.duration(to: clock.now) < .seconds(1), "the main actor runs on while the read waits")
        #expect(monitor.drives.isEmpty)
        // Events while it reads: folded into one more read.
        #expect(monitor.refresh() == first)
        #expect(monitor.refresh() == first)
        reads.gate.signal()
        try? await Task.sleep(for: .milliseconds(100))
        reads.gate.signal()
        await first.value
        #expect(reads.lock.withLock { reads.count } == 2)
        #expect(monitor.drives == [drive])
    }

    // MARK: Terminator

    func spawn(_ script: String) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        try p.run()
        usleep(300_000)
        return p
    }

    func asBlocker(_ p: Process, name: String = "sleep") -> Blocker {
        Blocker(pid: p.processIdentifier, name: name, path: BlockerScanner.executablePath(p.processIdentifier),
                isPrivileged: false, files: [], hasWorkingDirectory: false, isDissenter: false)
    }

    @Test func terminateEndsProcess() async throws {
        let p = try spawn("exec sleep 60")
        #expect(await Terminator.terminate([asBlocker(p)], wait: .seconds(3)) == .done)
        p.waitUntilExit()
        #expect(p.terminationReason == .uncaughtSignal)
        #expect(p.terminationStatus == SIGTERM)
    }

    @Test func shellGetsHangup() async throws {
        let p = try spawn("exec sleep 60")
        #expect(await Terminator.terminate([asBlocker(p, name: "zsh")], wait: .seconds(3)) == .done)
        p.waitUntilExit()
        #expect(p.terminationStatus == SIGHUP)
    }

    @Test func stubbornProcessNeedsForceQuit() async throws {
        let p = try spawn("trap '' TERM HUP; while :; do sleep 0.1; done")
        let b = asBlocker(p, name: "stubborn")
        #expect(await Terminator.terminate([b], wait: .milliseconds(600)) == .remaining([p.processIdentifier]))
        #expect(await Terminator.forceQuit([b], wait: .seconds(3)) == .done)
        p.waitUntilExit()
        #expect(p.terminationStatus == SIGKILL)
    }

    @Test func protectedAndReusedPIDsAreLeftAlone() async throws {
        let p = try spawn("exec sleep 60")
        defer { p.terminate() }
        let protected = Blocker(pid: p.processIdentifier, name: "Finder", path: nil, isPrivileged: false,
                                files: [], hasWorkingDirectory: false, isDissenter: false)
        let reused = Blocker(pid: p.processIdentifier, name: "sleep", path: "/bin/something-else", isPrivileged: false,
                             files: [], hasWorkingDirectory: false, isDissenter: false)
        #expect(await Terminator.terminate([protected, reused], wait: .milliseconds(300)) == .done)
        #expect(p.isRunning)
        #expect(!Terminator.stillSame(reused))
        #expect(Terminator.stillSame(asBlocker(p)))
        let pathless = Blocker(pid: p.processIdentifier, name: "x", path: nil, isPrivileged: false,
                               files: [], hasWorkingDirectory: false, isDissenter: false)
        #expect(Terminator.stillSame(pathless))
    }

    // MARK: Terminator, with the system replaced

    /// Records what the terminator asked of the system; ends the test's
    /// own processes where the real action would.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _apps: [pid_t] = []
        private var _signals: [String] = []
        private var _runs: [[String]] = []
        var apps: [pid_t] { lock.withLock { _apps } }
        var signals: [String] { lock.withLock { _signals } }
        var runs: [[String]] { lock.withLock { _runs } }

        func system(apps appPIDs: Set<pid_t> = [], denied: Set<pid_t> = [], end: [pid_t] = [],
                    adminResult: (Int32, String) = (0, "")) -> Terminator.System {
            Terminator.System(
                quitApp: { pid in
                    guard appPIDs.contains(pid) else { return false }
                    self.lock.withLock { self._apps.append(pid) }
                    kill(pid, SIGTERM)
                    return true
                },
                signal: { pid, sig in
                    self.lock.withLock { self._signals.append("\(pid):\(sig)") }
                    return denied.contains(pid) ? EPERM : 0
                },
                run: { tool, args in
                    self.lock.withLock { self._runs.append([tool] + args) }
                    if adminResult.0 == 0 { for pid in end { kill(pid, SIGKILL) } }
                    return (status: adminResult.0, error: adminResult.1)
                })
        }
    }

    @Test func appsAreAskedToQuit() async throws {
        let p = try spawn("exec sleep 60")
        let r = Recorder()
        let outcome = await Terminator.terminate([asBlocker(p, name: "Preview")], wait: .seconds(3),
                                                 system: r.system(apps: [p.processIdentifier]))
        #expect(outcome == .done)
        #expect(r.apps == [p.processIdentifier])
        #expect(r.signals.isEmpty)
    }

    @Test func timeMachineBackupIsStopped() async throws {
        let p = try spawn("exec sleep 60")
        let r = Recorder()
        let outcome = await Terminator.terminate([asBlocker(p, name: "backupd")], wait: .seconds(3),
                                                 system: r.system(end: [p.processIdentifier]))
        #expect(outcome == .done)
        #expect(r.runs == [["/usr/bin/tmutil", "stopbackup"]])
        #expect(r.signals.isEmpty)
    }

    @Test func otherUsersProcessesNeedAnAdministrator() async throws {
        let p = try spawn("exec sleep 60")
        defer { p.terminate() }
        let pid = p.processIdentifier
        let b = asBlocker(p, name: "mds_stores")

        // The user cancels the password prompt: nothing is ended.
        let cancelled = Recorder()
        #expect(await Terminator.terminate([b], wait: .milliseconds(300),
                                           system: cancelled.system(denied: [pid], end: [pid],
                                                                    adminResult: (1, "execution error: User canceled. (-128)"))) == .cancelled)
        #expect(p.isRunning)
        #expect(cancelled.signals == ["\(pid):\(SIGTERM)"])
        #expect(cancelled.runs == [["/usr/bin/osascript", "-e", Terminator.adminScript(force: false, pids: [pid])]])

        // Another failure (the process ended meanwhile) is no cancellation.
        let failed = Recorder()
        #expect(await Terminator.terminate([b], wait: .milliseconds(300),
                                           system: failed.system(denied: [pid], adminResult: (1, "some error"))) == .remaining([pid]))

        // The password is given: root ends it.
        let given = Recorder()
        #expect(await Terminator.forceQuit([b], wait: .seconds(3), system: given.system(denied: [pid], end: [pid])) == .done)
        #expect(given.signals == ["\(pid):\(SIGKILL)"])
        #expect(given.runs.first?.last == Terminator.adminScript(force: true, pids: [pid]))
    }

    @Test func forceQuitSignalsAppsAndBackupsToo() async throws {
        let app = try spawn("exec sleep 60")
        let backup = try spawn("exec sleep 60")
        let r = Recorder()
        let live = Terminator.System.live
        let system = Terminator.System(quitApp: r.system(apps: [app.processIdentifier]).quitApp,
                                       signal: live.signal, run: r.system().run)
        let outcome = await Terminator.forceQuit([asBlocker(app, name: "Preview"), asBlocker(backup, name: "backupd")],
                                                 wait: .seconds(3), system: system)
        #expect(outcome == .done)
        #expect(r.apps.isEmpty)
        #expect(r.runs.isEmpty)
        app.waitUntilExit()
        backup.waitUntilExit()
        #expect(app.terminationStatus == SIGKILL)
        #expect(backup.terminationStatus == SIGKILL)
    }

    @Test func liveSystemActions() async throws {
        let live = Terminator.System.live
        // Not an app: a plain process has no NSRunningApplication to quit.
        let p = try spawn("exec sleep 60")
        #expect(!live.quitApp(p.processIdentifier))
        #expect(live.signal(p.processIdentifier, SIGTERM) == 0)
        p.waitUntilExit()
        #expect(live.signal(1, 0) == EPERM) // launchd is root's: only checked, not signalled
        #expect(live.signal(p.processIdentifier, 0) == ESRCH)
        let result = await live.run("/bin/sh", ["-c", "echo oops >&2; exit 3"])
        #expect(result.status == 3)
        #expect(result.error == "oops\n")
    }

    @Test func runReadsLargeErrorOutputAndMissingTools() async {
        // More than a pipe holds: the tool must not stall writing it.
        let big = await Terminator.run("/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' x >&2"])
        #expect(big.status == 0)
        #expect(big.error.utf8.count == 300_000)
        let missing = await Terminator.run("/nonexistent/tool", [])
        #expect(missing.status == -1)
        #expect(!missing.error.isEmpty)
    }

    @Test func administratorScript() {
        #expect(Terminator.adminScript(force: false, pids: [12, 34])
                == "do shell script \"/bin/kill -TERM 12 34 2>/dev/null; exit 0\" with administrator privileges")
        #expect(Terminator.adminScript(force: true, pids: [5]).contains("/bin/kill -KILL 5 "))
        #expect(Terminator.adminCancelled(status: 1, error: "execution error: User canceled. (-128)"))
        #expect(!Terminator.adminCancelled(status: 1, error: "other"))
        #expect(!Terminator.adminCancelled(status: 0, error: "(-128)"))
    }

    @Test func systemServicesEndProcesses() async throws {
        let services = SystemEjectServices(ejector: Ejector())
        let gentle = try spawn("exec sleep 60")
        #expect(await services.terminate([asBlocker(gentle)]) == .done)
        let stubborn = try spawn("trap '' TERM HUP; while :; do sleep 0.1; done")
        #expect(await services.forceQuit([asBlocker(stubborn, name: "stubborn")]) == .done)
        stubborn.waitUntilExit()
        #expect(stubborn.terminationStatus == SIGKILL)
        let start = ContinuousClock.now
        await services.pause(.milliseconds(50))
        #expect(ContinuousClock.now - start >= .milliseconds(50))
    }
}
