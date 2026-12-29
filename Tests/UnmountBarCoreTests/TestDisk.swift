import Darwin
import Foundation
@testable import UnmountBarCore

/// A small disk image attached for a test: a real disk to DiskArbitration,
/// so the tests exercise the same paths as a USB hard disk.
final class TestDisk: @unchecked Sendable {
    enum FileSystem: String { case hfs = "HFS+", apfs = "APFS", exfat = "ExFAT", fat = "MS-DOS" }

    let image: URL
    let name: String
    let mountPath: String
    /// The volume's device (`disk9s1`).
    let volume: String
    /// The password, for an encrypted APFS volume.
    let password: String?
    /// The physical whole disk (`disk8`).
    let physical: String
    /// All device entries hdiutil reported.
    let entries: [String]

    /// `browsable: false` keeps it out of Finder and Spotlight (`-nobrowse`).
    /// A `password` makes it an encrypted APFS volume.
    init(_ fs: FileSystem = .hfs, browsable: Bool = false, sizeMB: Int = 16, password: String? = nil) throws {
        self.password = password
        name = "WLT\(UInt32.random(in: 100_000...999_999))"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("unmountbar-tests", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        image = dir.appendingPathComponent("\(name).dmg")
        try Self.run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(sizeMB)m", "-fs", fs.rawValue,
                                          "-volname", name, image.path])
        var args = ["attach", "-plist", "-noautoopen", "-noverify", image.path]
        if !browsable { args.insert("-nobrowse", at: 1) }
        let plist = try Self.run("/usr/bin/hdiutil", args)
        guard let root = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let entities = root["system-entities"] as? [[String: Any]] else {
            throw TestDiskError.badOutput
        }
        entries = entities.compactMap { ($0["dev-entry"] as? String)?.replacingOccurrences(of: "/dev/", with: "") }
        // The physical whole disk: the lowest-numbered `diskN` (an APFS
        // image also lists its synthesized container, numbered after it).
        let wholes = entries.filter { $0.range(of: #"^disk\d+$"#, options: .regularExpression) != nil }
        guard let first = wholes.min(by: { Int($0.dropFirst(4))! < Int($1.dropFirst(4))! }),
              let mounted = entities.first(where: { $0["mount-point"] != nil }),
              var mount = mounted["mount-point"] as? String,
              let dev = (mounted["dev-entry"] as? String)?.replacingOccurrences(of: "/dev/", with: "") else {
            throw TestDiskError.badOutput
        }
        physical = first
        volume = dev
        if let password {
            // Erased again as an encrypted volume; it comes back mounted.
            try Self.run("/usr/sbin/diskutil", ["apfs", "eraseVolume", dev, "-name", name, "-passphrase", password])
            let info = try Self.run("/usr/sbin/diskutil", ["info", "-plist", dev])
            guard let d = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
                  let point = d["MountPoint"] as? String, !point.isEmpty else { throw TestDiskError.badOutput }
            mount = point
        }
        mountPath = mount
        // Keep Spotlight off it: the tests decide who holds the disk.
        FileManager.default.createFile(atPath: mountPath + "/.metadata_never_index", contents: nil)
    }

    var isAttached: Bool {
        let out = (try? Self.run("/usr/bin/hdiutil", ["info"])) ?? Data()
        return String(decoding: out, as: UTF8.self).contains(image.path)
    }

    var isMounted: Bool { Ejector.isMountPoint(mountPath) }

    /// A Drive as DriveCatalog would build it.
    var drive: Drive {
        Drive(id: physical, model: nil, kind: .diskImage, isEjectable: true, volumes: [
            VolumeInfo(bsdName: volume, name: name, mountPath: isMounted ? mountPath : nil, format: nil,
                       totalBytes: nil, availableBytes: nil, isReadOnly: false, isEncrypted: password != nil),
        ])
    }

    /// Starts a shell that holds the disk; it is killed in `detach`.
    @discardableResult
    func hold(_ script: String) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = URL(fileURLWithPath: "/")
        try p.run()
        holders.append(p)
        // Give it a moment to open what it holds.
        usleep(400_000)
        return p
    }

    private var holders: [Process] = []

    func detach() {
        for h in holders where h.isRunning { kill(h.processIdentifier, SIGKILL) }
        for h in holders { h.waitUntilExit() }
        if isAttached { _ = try? Self.run("/usr/bin/hdiutil", ["detach", "-force", "-quiet", "/dev/\(physical)"]) }
        try? FileManager.default.removeItem(at: image)
    }

    deinit { detach() }

    @discardableResult
    static func run(_ tool: String, _ args: [String]) throws -> Data {
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw TestDiskError.failed(tool, args, p.terminationStatus) }
        return data
    }
}

enum TestDiskError: Error {
    case badOutput
    case failed(String, [String], Int32)
}

/// Waits until a condition holds, up to a timeout.
@MainActor
func eventually(_ timeout: Duration = .seconds(10), _ condition: @MainActor () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: timeout)
    while clock.now < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(100))
    }
    return condition()
}
