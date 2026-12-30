import Foundation
import Testing
@testable import UnmountBarCore

@Suite("Updates")
struct UpdateTests {
    @Test func versionOrder() {
        #expect(Versions.isNewer("0.2.1-alpha", than: "0.2.0-alpha"))
        #expect(Versions.isNewer("v1.10.0", than: "1.9.2"))
        #expect(Versions.isNewer("1.0.0", than: "1.0.0-beta.1"))
        #expect(Versions.isNewer("1.0.0-beta", than: "1.0.0-alpha"))
        #expect(Versions.isNewer("1.0.0-alpha.2", than: "1.0.0-alpha.1"))
        #expect(Versions.isNewer("1.0.0-alpha.1", than: "1.0.0-alpha"))
        #expect(Versions.isNewer("1.0.1", than: "1.0"))
        #expect(!Versions.isNewer("1.0", than: "1.0.0"))
        #expect(!Versions.isNewer("0.2.0-alpha", than: "0.2.0-alpha"))
        #expect(!Versions.isNewer("1.0.0-beta.1", than: "1.0.0"))
        #expect(Versions.isPrerelease("v0.2.1-alpha"))
        #expect(!Versions.isPrerelease("1.0.0"))
        #expect(Versions.normalized("v1.2") == "1.2")
    }

    static func feed(_ items: [(tag: String, pre: Bool, draft: Bool, assets: [String])]) -> Data {
        let list = items.map { i -> [String: Any] in
            ["tag_name": i.tag, "html_url": "https://github.com/o/r/releases/tag/\(i.tag)", "draft": i.draft,
             "prerelease": i.pre,
             "assets": i.assets.map { ["name": $0, "browser_download_url": "https://example.com/\($0)"] }]
        }
        return try! JSONSerialization.data(withJSONObject: list)
    }

    @Test func newestRelease() throws {
        let data = Self.feed([
            ("v0.3.0-beta", true, false, ["UnmountBar-0.3.0-beta.dmg", "UnmountBar-0.3.0-beta.dmg.sha256"]),
            ("v0.2.1", false, false, ["UnmountBar-0.2.1.dmg", "UnmountBar-0.2.1.dmg.sha256"]),
            ("v0.9.0", false, true, ["UnmountBar-0.9.0.dmg", "UnmountBar-0.9.0.dmg.sha256"]), // a draft
            ("v0.5.0", false, false, ["UnmountBar-0.5.0.dmg"]), // no checksum
            ("v0.6.0", false, false, ["Other-0.6.0.dmg", "Other-0.6.0.dmg.sha256"]), // not ours
            ("v0.1.0-alpha", true, false, ["WhoLocks-0.1.0-alpha.dmg", "WhoLocks-0.1.0-alpha.dmg.sha256"]),
        ])
        let pre = try #require(try ReleaseFeed.newest(in: data, includePrereleases: true))
        #expect(pre.version == "0.3.0-beta")
        #expect(pre.image.lastPathComponent == "UnmountBar-0.3.0-beta.dmg")
        #expect(pre.checksum.lastPathComponent == "UnmountBar-0.3.0-beta.dmg.sha256")
        #expect(pre.page.absoluteString.hasSuffix("/v0.3.0-beta"))
        #expect(try ReleaseFeed.newest(in: data, includePrereleases: false)?.version == "0.2.1")
        #expect(try ReleaseFeed.newest(in: Self.feed([]), includePrereleases: true) == nil)
        #expect(throws: DecodingError.self) { try ReleaseFeed.newest(in: Data("{}".utf8), includePrereleases: true) }
    }

    @Test func checksumFile() throws {
        let hex = String(repeating: "ab", count: 32)
        #expect(UpdateInstaller.checksum(in: Data("\(hex.uppercased())  UnmountBar-1.dmg\n".utf8)) == hex)
        #expect(UpdateInstaller.checksum(in: Data("nonsense".utf8)) == nil)
        #expect(UpdateInstaller.checksum(in: Data()) == nil)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("wl-sha-\(UUID())")
        try Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try UpdateInstaller.sha256(of: file) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func errorsReadWell() {
        for e: UpdateError in [.noAnswer, .downloadFailed, .damaged, .notThisApp, .notSigned, .cannotReplace("/Applications")] {
            #expect(e.errorDescription?.isEmpty == false)
        }
        #expect(UpdateError.cannotReplace("/Applications").errorDescription?.contains("/Applications") == true)
        #expect(UpdateError.tool("hdiutil", 1).errorDescription == "hdiutil (1)")
    }
}

/// The whole install on real files: a small signed app in a disk image,
/// downloaded from file URLs, checked, unpacked and put in place.
@Suite("Update installer", .serialized, .timeLimit(.minutes(2)))
struct UpdateInstallerTests {
    static let bundleID = "io.github.milka713.UnmountBar.tests"
    /// The fixtures are signed ad hoc: only their identifier can be required.
    static let requirement = UpdateInstaller.requirement(team: nil, bundleIdentifier: bundleID)

    final class Fixture {
        let root: URL
        let image: URL
        let checksum: URL

        /// `bundleID` and a valid signature unless told otherwise.
        init(bundleID: String = UpdateInstallerTests.bundleID, version: String = "9.9.9",
             breakSignature: Bool = false, wrongChecksum: Bool = false) throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent("wl-update-\(UUID())")
            let source = root.appendingPathComponent("source")
            let app = source.appendingPathComponent("Unmount Bar.app")
            let macos = app.appendingPathComponent("Contents/MacOS")
            try fm.createDirectory(at: macos, withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleExecutable": "UnmountBar",
                                        "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: app.appendingPathComponent("Contents/Info.plist"))
            let exe = macos.appendingPathComponent("UnmountBar")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exe)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
            try TestDisk.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
            if breakSignature { try Data("#!/bin/sh\nexit 1\n".utf8).write(to: exe) }
            image = root.appendingPathComponent("UnmountBar-\(version).dmg")
            try TestDisk.run("/usr/bin/hdiutil", ["create", "-quiet", "-fs", "HFS+", "-volname", "UnmountBar",
                                                  "-srcfolder", source.path, image.path])
            let sum = wrongChecksum ? String(repeating: "0", count: 64) : try UpdateInstaller.sha256(of: image)
            checksum = root.appendingPathComponent(image.lastPathComponent + ".sha256")
            try Data("\(sum)  \(image.lastPathComponent)\n".utf8).write(to: checksum)
        }

        var release: AppRelease {
            AppRelease(version: "9.9.9", page: URL(string: "https://example.com")!, image: image, checksum: checksum)
        }

        /// The app being updated, in a folder of its own.
        func installedApp() throws -> URL {
            let folder = root.appendingPathComponent("Applications")
            let app = folder.appendingPathComponent("Unmount Bar.app")
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            try Data("old".utf8).write(to: app.appendingPathComponent("Contents/old"))
            return app
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    @Test func downloadsChecksUnpacksAndReplaces() async throws {
        let f = try Fixture()
        let target = try f.installedApp()
        try UpdateInstaller.checkReplaceable(target)
        let work = try UpdateInstaller.workFolder(next: target)
        defer { try? FileManager.default.removeItem(at: work) }
        let installer = UpdateInstaller(bundleIdentifier: Self.bundleID, requirement: Self.requirement)
        let image = try await installer.download(f.release, into: work) { _ in }
        #expect(FileManager.default.fileExists(atPath: image.path))
        let app = try await installer.unpack(image, into: work)
        #expect(Bundle(url: app)?.bundleIdentifier == Self.bundleID)
        try UpdateInstaller.replace(target, with: app)
        #expect(Bundle(url: target)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == "9.9.9")
        #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("Contents/old").path))
    }

    @Test func damagedDownloadIsRefused() async throws {
        let f = try Fixture(wrongChecksum: true)
        let work = f.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        await #expect(throws: UpdateError.damaged) {
            _ = try await UpdateInstaller(bundleIdentifier: Self.bundleID, requirement: Self.requirement).download(f.release, into: work) { _ in }
        }
    }

    @Test func anotherAppIsRefused() async throws {
        let f = try Fixture(bundleID: "com.example.other")
        let work = f.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        await #expect(throws: UpdateError.notThisApp) {
            _ = try await UpdateInstaller(bundleIdentifier: Self.bundleID, requirement: Self.requirement).unpack(f.image, into: work)
        }
    }

    @Test func brokenSignatureIsRefused() async throws {
        let f = try Fixture(breakSignature: true)
        let work = f.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        await #expect(throws: UpdateError.notSigned) {
            _ = try await UpdateInstaller(bundleIdentifier: Self.bundleID, requirement: Self.requirement).unpack(f.image, into: work)
        }
    }

    /// A valid signature from anyone else (here ad hoc) is refused: the
    /// release must be signed by the app's own team.
    @Test func anotherSignerIsRefused() async throws {
        let f = try Fixture()
        let work = f.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let installer = UpdateInstaller(bundleIdentifier: Self.bundleID,
                                        requirement: UpdateInstaller.requirement(team: "ABCDE12345", bundleIdentifier: Self.bundleID))
        await #expect(throws: UpdateError.notSigned) { _ = try await installer.unpack(f.image, into: work) }
    }

    @Test func requirementNamesTeamAndIdentifier() {
        #expect(UpdateInstaller.requirement(team: "T1", bundleIdentifier: "a.b")
                == #"anchor apple generic and identifier "a.b" and certificate leaf[subject.OU] = "T1""#)
        #expect(UpdateInstaller.requirement(team: nil, bundleIdentifier: "a.b") == #"identifier "a.b""#)
        #expect(UpdateInstaller.runningTeamIdentifier() == nil, "the test runner is not signed by a team")
    }

    @Test func imageWithoutTheAppIsRefused() async throws {
        let f = try Fixture()
        let work = f.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var installer = UpdateInstaller(bundleIdentifier: Self.bundleID, requirement: Self.requirement)
        installer.appName = "Missing.app"
        await #expect(throws: UpdateError.notThisApp) { _ = try await installer.unpack(f.image, into: work) }
    }

    @Test func missingDownloadFails() async throws {
        let f = try Fixture()
        let work = f.root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var release = f.release
        release.image = f.root.appendingPathComponent("nothing.dmg")
        await #expect(throws: (any Error).self) {
            _ = try await UpdateInstaller(bundleIdentifier: Self.bundleID, requirement: Self.requirement).download(release, into: work) { _ in }
        }
    }

    @Test func readOnlyFolderCannotBeReplaced() throws {
        let f = try Fixture()
        let target = try f.installedApp()
        let folder = target.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        #expect(throws: UpdateError.cannotReplace(folder.path)) { try UpdateInstaller.checkReplaceable(target) }
    }

    @Test func liveFeedAnswersOrFailsCleanly() async {
        // The real GitHub API: a list, or a clean error offline; never a hang.
        do {
            let data = try await ReleaseFeed.fetch("milka713/Unmount-Bar")
            _ = try ReleaseFeed.newest(in: data, includePrereleases: true)
        } catch {
            #expect(error is UpdateError || error is URLError || error is DecodingError)
        }
    }
}
