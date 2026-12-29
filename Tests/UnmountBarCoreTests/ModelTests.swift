import DiskArbitration
import Foundation
import Testing
@testable import UnmountBarCore

@Suite("Process catalog")
struct ProcessCatalogTests {
    @Test(arguments: [
        ("mds_stores", ProcessRole.spotlight), ("mdworker_shared", .spotlight), ("corespotlightd", .spotlight),
        ("backupd", .timeMachine), ("photoanalysisd", .photos), ("QuickLookUIService", .quickLook),
        ("fseventsd", .systemService), ("systemmigrationd", .systemService), ("zsh", .shell), ("bash", .shell),
        ("WindowServer", .protected), ("Finder", .protected), ("Preview", .other), ("vlc", .other),
    ])
    func roles(name: String, role: ProcessRole) {
        #expect(ProcessCatalog.role(of: name, pid: 500) == role)
    }

    @Test func lowPIDsAreProtected() {
        #expect(ProcessCatalog.role(of: "anything", pid: 0) == .protected)
        #expect(ProcessCatalog.role(of: "anything", pid: 1) == .protected)
        #expect(!ProcessCatalog.mayTerminate(name: "anything", pid: 1))
    }

    @Test func mayTerminate() {
        #expect(ProcessCatalog.mayTerminate(name: "Preview", pid: 500))
        #expect(ProcessCatalog.mayTerminate(name: "mds_stores", pid: 500))
        #expect(!ProcessCatalog.mayTerminate(name: "Finder", pid: 500))
        #expect(!ProcessCatalog.mayTerminate(name: "loginwindow", pid: 500))
        #expect(!ProcessCatalog.mayTerminate(name: "Preview", pid: getpid()))
    }

    @Test func everyRoleHasWords() {
        let all: [ProcessRole] = [.spotlight, .timeMachine, .photos, .quickLook, .systemService, .shell, .protected, .other]
        for role in all {
            #expect(!ProcessCatalog.friendlyName(for: role, name: "x").isEmpty)
            #expect((ProcessCatalog.explanation(for: role) == nil) == (role == .other))
        }
        #expect(ProcessCatalog.friendlyName(for: .other, name: "vlc") == "vlc")
        #expect(ProcessCatalog.friendlyName(for: .systemService, name: "fseventsd") == "fseventsd")
        #expect(ProcessCatalog.friendlyName(for: .spotlight, name: "mds") != "mds")
    }
}

@Suite("Drive model")
struct DriveModelTests {
    func volume(_ name: String, total: Int64?, free: Int64?) -> VolumeInfo {
        VolumeInfo(bsdName: nil, name: name, mountPath: "/Volumes/\(name)", format: nil,
                   totalBytes: total, availableBytes: free, isReadOnly: false)
    }

    @Test func namesAndTotals() {
        let d = Drive(id: "disk4", model: "WD", kind: .usb, isEjectable: true,
                      volumes: [volume("A", total: 100, free: 40), volume("B", total: 50, free: nil)])
        #expect(d.displayName == "A, B")
        #expect(d.totalBytes == 150)
        #expect(d.availableBytes == 40)
        #expect(d.volumes.first?.id == "/Volumes/A")
    }

    @Test func unknownTotals() {
        let d = Drive(id: "x", model: nil, kind: .network, isEjectable: false, volumes: [volume("N", total: nil, free: nil)])
        #expect(d.totalBytes == nil)
        #expect(d.availableBytes == nil)
    }

    @Test(arguments: [
        ("USB", DriveKind.usb), ("Thunderbolt", .thunderbolt), ("Secure Digital", .sdCard),
        ("Virtual Interface", .diskImage), ("SATA", .other), (nil, .other),
    ] as [(String?, DriveKind)])
    func kinds(proto: String?, kind: DriveKind) {
        #expect(DriveCatalog.kind(protocol: proto) == kind)
    }

    @Test func diskImageAndModel() {
        #expect(DriveCatalog.isDiskImage([kDADiskDescriptionDeviceModelKey as String: "Disk Image  "]))
        #expect(DriveCatalog.isDiskImage([kDADiskDescriptionDeviceProtocolKey as String: "Virtual Interface"]))
        #expect(!DriveCatalog.isDiskImage([kDADiskDescriptionDeviceProtocolKey as String: "USB"]))
        #expect(DriveCatalog.deviceModel([kDADiskDescriptionDeviceVendorKey as String: " WD ",
                                          kDADiskDescriptionDeviceModelKey as String: "Elements 25A2 "]) == "WD Elements 25A2")
        #expect(DriveCatalog.deviceModel([kDADiskDescriptionDeviceModelKey as String: "Model"]) == "Model")
        #expect(DriveCatalog.deviceModel([:]) == nil)
    }

    @Test func blockerWriting() {
        #expect(blocker(1, writing: true).isWriting)
        #expect(!blocker(1).isWriting)
        #expect(blocker(7).id == 7)
    }
}

@Suite("Dissenter mapping")
struct DissenterTests {
    func dissenter(_ status: Int32, _ text: String? = nil) -> DADissenter {
        DADissenterCreate(kCFAllocatorDefault, status, text as CFString?)
    }

    @Test func noDissenterMeansDone() {
        #expect(Ejector.result(of: nil) == .ejected)
    }

    @Test func busyStatuses() {
        #expect(Ejector.result(of: dissenter(DAReturn(kDAReturnBusy))) == .busy(dissenter: nil))
        #expect(Ejector.result(of: dissenter(DAReturn(kDAReturnExclusiveAccess))) == .busy(dissenter: nil))
        // EBUSY as diskarbitrationd reports it: 0xC000 | errno.
        #expect(Ejector.result(of: dissenter(0xC000 | EBUSY)) == .busy(dissenter: nil))
    }

    @Test func notMountedIsDone() {
        #expect(Ejector.result(of: dissenter(DAReturn(kDAReturnNotMounted))) == .ejected)
    }

    @Test func otherErrors() {
        let unix = Ejector.result(of: dissenter(0xC000 | EPERM))
        #expect(unix == .failed(status: 0xC000 | EPERM, message: String(cString: strerror(EPERM))))
        let named = Ejector.result(of: dissenter(DAReturn(kDAReturnNotPermitted), "Nope"))
        #expect(named == .failed(status: DAReturn(kDAReturnNotPermitted), message: "Nope"))
        let bare = Ejector.result(of: dissenter(DAReturn(kDAReturnError)))
        #expect(bare == .failed(status: DAReturn(kDAReturnError), message: nil))
    }
}
