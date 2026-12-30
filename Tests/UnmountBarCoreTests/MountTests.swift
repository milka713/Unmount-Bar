import DiskArbitration
import Foundation
import Testing
@testable import UnmountBarCore

/// Unmounting a drive without ejecting it, and mounting it again, on real
/// disk images.
@MainActor
@Suite("Mounting", .serialized, .timeLimit(.minutes(1)))
struct MountTests {
    let session: DASession = {
        let s = DASessionCreate(kCFAllocatorDefault)!
        return s
    }()

    func listed(_ disk: TestDisk) -> Drive? {
        DriveCatalog.snapshot(session: session).first { $0.id == disk.physical }
    }

    @Test(arguments: [TestDisk.FileSystem.hfs, .apfs, .exfat])
    func unmountKeepsTheDiskAndMountsAgain(_ fs: TestDisk.FileSystem) async throws {
        let disk = try TestDisk(fs, browsable: true)
        defer { disk.detach() }
        #expect(listed(disk)?.isMounted == true)

        #expect(await Ejector().unmount(disk.drive) == .ejected)
        #expect(!disk.isMounted)
        #expect(disk.isAttached, "still connected")

        // Still listed, its volume without a mount point.
        let drive = try #require(listed(disk))
        let volume = try #require(drive.volumes.first { $0.bsdName == disk.volume })
        #expect(!volume.isMounted)
        #expect(!drive.isMounted)
        #expect(drive.mountPaths.isEmpty)
        #expect(drive.unmountedVolumes == [volume])
        #expect(volume.name == disk.name)
        #expect(!volume.isEncrypted)
        #expect(volume.totalBytes ?? 0 > 0)

        #expect(await Mounter().mount(volume) == .mounted)
        #expect(await Mounter().mount(volume) == .mounted, "mounted already: done, no error")
        // At once: no moment where the drive drops out of the list.
        #expect(listed(disk)?.volumes.first { $0.bsdName == disk.volume }?.isMounted == true)
    }

    @Test func encryptedVolumeAsksForItsPassword() async throws {
        let disk = try TestDisk(.apfs, browsable: true, password: "wl-test-pass")
        defer { disk.detach() }
        #expect(listed(disk)?.volumes.first?.isEncrypted == true)

        #expect(await Ejector().unmount(disk.drive) == .ejected)
        #expect(disk.isAttached)
        let volume = try #require(listed(disk)?.volumes.first { $0.bsdName == disk.volume })
        #expect(volume.isEncrypted)
        #expect(!volume.isMounted)

        // macOS locked it on unmount: a plain mount is refused.
        let mounter = Mounter()
        #expect(await mounter.mount(volume) == .needsPassword)
        guard case .failed(let message) = await mounter.unlock(volume, password: "wrong") else {
            Issue.record("a wrong password unlocked it")
            return
        }
        #expect(!message.isEmpty)
        let session = DASessionCreate(kCFAllocatorDefault)!
        let bsd = try #require(volume.bsdName)
        let da = try #require(DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd))
        #expect(PhysicalDisk.isLocked(da))
        #expect(await mounter.unlock(volume, password: "wl-test-pass") == .unlocked)
        #expect(!PhysicalDisk.isLocked(da), "unlocked, not yet mounted")
        #expect(await mounter.mount(volume) == .mounted)
        #expect(listed(disk)?.volumes.first?.isMounted == true)
    }

    @Test func flowUnmountsAHeldDiskAndLeavesItConnected() async throws {
        let disk = try TestDisk()
        defer { disk.detach() }
        try disk.hold("cd '\(disk.mountPath)' && exec sleep 60")
        var asked: [DriveAction] = []
        let flow = EjectFlow(services: SystemEjectServices(ejector: Ejector()), action: .unmount) { context in
            asked.append(context.action)
            return .quitAndEject
        }
        flow.retryDelays = []
        #expect(await flow.run(disk.drive) == .ejected)
        #expect(asked == [.unmount])
        #expect(!disk.isMounted)
        #expect(disk.isAttached)
    }

    @Test func volumesThatCannotBeFound() async {
        let ghost = VolumeInfo(bsdName: nil, name: "Ghost", mountPath: nil, format: nil,
                               totalBytes: nil, availableBytes: nil, isReadOnly: false, isEncrypted: true)
        let mounter = Mounter()
        #expect(await mounter.mount(ghost) == .failed(status: -1, message: nil))
        #expect(await mounter.unlock(ghost, password: "x") == .failed(message: ""))
        let gone = VolumeInfo(bsdName: "disk999s9", name: "Gone", mountPath: nil, format: nil,
                              totalBytes: nil, availableBytes: nil, isReadOnly: false)
        guard case .failed = await mounter.mount(gone) else {
            Issue.record("mounted a disk that is not there")
            return
        }
    }

    @Test func unlockMessageDropsProgress() {
        let output = """
        Unlocking any cryptographic user on APFS Volume disk13s1
        Passphrase incorrect or user does not exist

        """
        #expect(Mounter.unlockMessage(output) == "Passphrase incorrect or user does not exist")
        #expect(Mounter.unlockMessage("") == "")
    }

    @Test func mountResultFromDissenter() {
        #expect(Mounter.result(of: nil) == .mounted)
        let locked = DADissenterCreate(kCFAllocatorDefault, DAReturn(bitPattern: 0xC000 | 77), nil)
        guard case .failed(let status, let message) = Mounter.result(of: locked) else {
            Issue.record("not a failure")
            return
        }
        #expect(status == DAReturn(bitPattern: 0xC04D))
        #expect(message == String(cString: strerror(77)))
    }

    @Test func toolPassesInputOnStandardInputOnly() async {
        let echoed = await Tool.run("/bin/cat", [], input: Data("secret".utf8))
        #expect(echoed.status == 0)
        #expect(echoed.output == "secret")
        let args = await Tool.run("/bin/sh", ["-c", "echo $#"], input: Data("secret".utf8))
        #expect(args.output == "0\n")
        let noInput = await Tool.run("/bin/cat", [])
        #expect(noInput.output.isEmpty, "no input: an empty standard input, never the terminal's")
    }

    @Test func driveHelpers() {
        let mounted = VolumeInfo(bsdName: "disk4s1", name: "A", mountPath: "/Volumes/A", format: nil,
                                 totalBytes: 10, availableBytes: 5, isReadOnly: false)
        let unmounted = VolumeInfo(bsdName: "disk4s2", name: "B", mountPath: nil, format: nil,
                                   totalBytes: 20, availableBytes: nil, isReadOnly: false)
        #expect(mounted.id == "disk4s1")
        #expect(VolumeInfo(bsdName: nil, name: "Share", mountPath: "/Volumes/Share", format: nil,
                           totalBytes: nil, availableBytes: nil, isReadOnly: false).id == "/Volumes/Share")
        #expect(VolumeInfo(bsdName: nil, name: "Odd", mountPath: nil, format: nil,
                           totalBytes: nil, availableBytes: nil, isReadOnly: false).id == "Odd")
        let drive = Drive(id: "disk4", model: nil, kind: .usb, isEjectable: true, volumes: [mounted, unmounted])
        #expect(drive.isMounted)
        #expect(drive.mountPaths == ["/Volumes/A"])
        #expect(drive.unmountedVolumes == [unmounted])
        #expect(DriveCatalog.isEncrypted([kDADiskDescriptionMediaEncryptedKey as String: true]))
        #expect(!DriveCatalog.isEncrypted([:]))
        #expect(DriveCatalog.isExternal([:]))
        #expect(!DriveCatalog.isExternal([kDADiskDescriptionDeviceInternalKey as String: true]))
    }

    @Test func startupDiskVolumesAreNeverListed() {
        // The startup disk's hidden volumes (Preboot, Recovery, VM...) are
        // unmounted, yet never offered.
        let drives = DriveCatalog.snapshot(session: session)
        let leaves = PhysicalDisk.leafMedia()
        #expect(!leaves.isEmpty)
        #expect(!drives.contains { $0.volumes.contains { $0.name == "Preboot" || $0.name == "Recovery" || $0.name == "VM" } })
    }
}
