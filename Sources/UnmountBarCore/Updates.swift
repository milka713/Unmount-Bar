import CryptoKit
import Foundation
import Security

/// A published version of the app: its disk image and the image's checksum.
public struct AppRelease: Sendable, Equatable {
    public var version: String
    /// The release's page on GitHub.
    public var page: URL
    public var image: URL
    public var checksum: URL

    public init(version: String, page: URL, image: URL, checksum: URL) {
        self.version = version
        self.page = page
        self.image = image
        self.checksum = checksum
    }
}

/// Version numbers as the releases are tagged: `v0.2.1-alpha`, `1.0.0`.
public enum Versions {
    public static func normalized(_ tag: String) -> String {
        tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }

    /// An alpha, beta or other pre-release.
    public static func isPrerelease(_ v: String) -> Bool { normalized(v).contains("-") }

    /// Semantic versions: 1.10.0 > 1.9.2, 1.0.0 > 1.0.0-beta.1 > 1.0.0-alpha.2,
    /// beta > alpha. A missing number counts as 0.
    public static func isNewer(_ a: String, than b: String) -> Bool {
        func split(_ s: String) -> (core: [Int], pre: [String]) {
            let parts = normalized(s).split(separator: "-", maxSplits: 1)
            let core = parts.first.map { $0.split(separator: ".").map { Int($0) ?? 0 } } ?? []
            let pre = parts.count > 1 ? parts[1].split(separator: ".").map(String.init) : []
            return (core, pre)
        }
        let x = split(a), y = split(b)
        for i in 0..<max(x.core.count, y.core.count) {
            let l = i < x.core.count ? x.core[i] : 0, r = i < y.core.count ? y.core[i] : 0
            if l != r { return l > r }
        }
        // Same numbers: a release beats any pre-release of it.
        if x.pre.isEmpty || y.pre.isEmpty { return x.pre.isEmpty && !y.pre.isEmpty }
        for (l, r) in zip(x.pre, y.pre) where l != r {
            if let li = Int(l), let ri = Int(r) { return li > ri }
            return l > r
        }
        return x.pre.count > y.pre.count
    }
}

/// The project's releases on GitHub. Asked only when the user checks for
/// updates: there is no checking in the background.
public enum ReleaseFeed {
    /// The disk images of this app are named `UnmountBar-<version>.dmg`.
    public static let imagePrefix = "UnmountBar-"

    public static func fetch(_ repository: String, session: URLSession = .shared) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases?per_page=30")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.noAnswer }
        return data
    }

    /// The newest published release with a disk image and its checksum.
    /// Pre-releases count only for someone already running one.
    public static func newest(in data: Data, includePrereleases: Bool) throws -> AppRelease? {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        struct Item: Decodable { let tag_name: String; let html_url: URL; let draft: Bool; let prerelease: Bool; let assets: [Asset] }
        let releases = try JSONDecoder().decode([Item].self, from: data).compactMap { r -> AppRelease? in
            guard !r.draft, includePrereleases || !r.prerelease,
                  let image = r.assets.first(where: { $0.name.hasPrefix(imagePrefix) && $0.name.hasSuffix(".dmg") }),
                  let sum = r.assets.first(where: { $0.name == image.name + ".sha256" }) else { return nil }
            return AppRelease(version: Versions.normalized(r.tag_name), page: r.html_url,
                              image: image.browser_download_url, checksum: sum.browser_download_url)
        }
        return releases.max { Versions.isNewer($1.version, than: $0.version) }
    }
}

public enum UpdateError: LocalizedError, Equatable {
    case noAnswer
    case downloadFailed
    case damaged
    case notThisApp
    case notSigned
    case cannotReplace(String)
    case tool(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .noAnswer: String(localized: "GitHub didn’t answer. Check the internet connection and try again.", bundle: .app)
        case .downloadFailed: String(localized: "The download failed.", bundle: .app)
        case .damaged: String(localized: "The download is damaged (its checksum doesn’t match).", bundle: .app)
        case .notThisApp: String(localized: "The download doesn’t contain Unmount Bar.", bundle: .app)
        case .notSigned: String(localized: "The new version’s signature isn’t valid.", bundle: .app)
        case .cannotReplace(let folder):
            String(localized: "Unmount Bar can’t replace itself in \(folder). Download the new version from GitHub instead.", bundle: .app)
        case .tool(let name, let status): "\(name) (\(status))"
        }
    }
}

/// Downloads a release, checks it and puts it in place of this app. Each
/// step on its own, so the updater can show where it is and stop between
/// them.
public struct UpdateInstaller: Sendable {
    /// The app's bundle name inside the disk image.
    public var appName = "Unmount Bar.app"
    /// The bundle identifier the new version must have.
    public var bundleIdentifier: String
    /// The code signing requirement the new version must meet. A valid
    /// signature alone is not enough: anyone can sign an app ad hoc.
    public var requirement: String

    public init(bundleIdentifier: String, requirement: String) {
        self.bundleIdentifier = bundleIdentifier
        self.requirement = requirement
    }

    /// What the new version's signature must meet. A build signed with a
    /// Developer ID takes only a release of the same team. A build signed
    /// ad hoc (no team) has nothing to pin, so it asks only for a valid
    /// signature with this bundle identifier; once it updates to a signed
    /// release, that release pins its team.
    public static func requirement(team: String?, bundleIdentifier: String) -> String {
        guard let team else { return "identifier \"\(bundleIdentifier)\"" }
        return "anchor apple generic and identifier \"\(bundleIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// The Developer ID team that signed the running app; nil for a build
    /// signed ad hoc or not at all.
    public static func runningTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any] else { return nil }
        return values[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// A folder for the download on the same volume as the app, so putting
    /// the new version in place is a rename.
    public static func workFolder(next target: URL) throws -> URL {
        try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: target, create: true)
    }

    /// Fails unless the app's folder lets it be replaced.
    public static func checkReplaceable(_ target: URL) throws {
        let fm = FileManager.default
        let folder = target.deletingLastPathComponent().path
        guard fm.isWritableFile(atPath: folder), fm.isWritableFile(atPath: target.path) else {
            throw UpdateError.cannotReplace(folder)
        }
    }

    /// The disk image, downloaded into `folder`, its checksum checked.
    public func download(_ release: AppRelease, into folder: URL,
                         progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let image = folder.appendingPathComponent(release.image.lastPathComponent)
        try await Download.run(release.image, to: image, progress: progress)
        let (sum, response) = try await URLSession.shared.data(from: release.checksum)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw UpdateError.downloadFailed }
        let want = Self.checksum(in: sum)
        let got = try await Task.detached { try Self.sha256(of: image) }.value
        guard let want, want == got else { throw UpdateError.damaged }
        return image
    }

    /// The new app, copied out of the disk image into `folder`, checked to
    /// be this app, signed by the same developer.
    public func unpack(_ image: URL, into folder: URL) async throws -> URL {
        let mount = folder.appendingPathComponent("mount")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try await Self.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-noverify",
                                                "-mountpoint", mount.path, image.path])
        let app = folder.appendingPathComponent(appName)
        var copyError: Error?
        do {
            try await Self.run("/usr/bin/ditto", [mount.appendingPathComponent(appName).path, app.path])
        } catch {
            copyError = error
        }
        try? await Self.run("/usr/bin/hdiutil", ["detach", "-force", mount.path])
        if copyError != nil { throw UpdateError.notThisApp }
        guard Bundle(url: app)?.bundleIdentifier == bundleIdentifier else { throw UpdateError.notThisApp }
        do {
            try await Self.run("/usr/bin/codesign", ["--verify", "--strict", "-R=" + requirement, app.path])
        } catch {
            throw UpdateError.notSigned
        }
        // Downloaded by the app, not a browser, but cleared anyway so the
        // relaunch never stops at a Gatekeeper prompt.
        try? await Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])
        return app
    }

    /// The new app in place of the old one.
    public static func replace(_ target: URL, with app: URL) throws {
        _ = try FileManager.default.replaceItemAt(target, withItemAt: app)
    }

    /// The first word of a `.sha256` file: `<hex>  <name>`.
    public static func checksum(in data: Data) -> String? {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).first
            .map { $0.lowercased() }
            .flatMap { $0.count == 64 && $0.allSatisfy(\.isHexDigit) ? $0 : nil }
    }

    public static func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func run(_ tool: String, _ arguments: [String]) async throws {
        let result = await Tool.run(tool, arguments)
        guard result.status == 0 else { throw UpdateError.tool(URL(fileURLWithPath: tool).lastPathComponent, result.status) }
    }
}

/// One file, its progress reported as it arrives.
private final class Download: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?

    private init(destination: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    static func run(_ url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let d = Download(destination: destination, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                d.continuation = c
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is gone once this returns: moved now.
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            moveError = UpdateError.downloadFailed
            return
        }
        do { try FileManager.default.moveItem(at: location, to: destination) } catch { moveError = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let e = error ?? moveError { continuation?.resume(throwing: e) } else { continuation?.resume() }
        continuation = nil
    }
}
