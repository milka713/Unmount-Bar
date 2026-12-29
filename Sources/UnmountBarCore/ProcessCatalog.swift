import Foundation

/// What a process is, so it can be named in plain words and ended in the
/// right way.
public enum ProcessRole: Sendable, Hashable {
    /// Spotlight indexing the disk. launchd starts it again on its own.
    case spotlight
    /// Time Machine backing up to the disk: stopped with `tmutil stopbackup`.
    case timeMachine
    /// Photos analysing or syncing a library on the disk.
    case photos
    /// Quick Look making previews.
    case quickLook
    /// Another macOS background service that launchd restarts on its own.
    case systemService
    /// A command-line shell, usually a Terminal window open on the disk.
    case shell
    /// Never to be ended: the system would stop working.
    case protected
    /// Anything else: an app or a program of the user's.
    case other
}

public enum ProcessCatalog {
    static let roles: [String: ProcessRole] = {
        var map: [String: ProcessRole] = [:]
        for n in ["mds", "mds_stores", "mdworker", "mdworker_shared", "mdsync", "mdbulkimport",
                  "corespotlightd", "managedcorespotlightd", "Spotlight"] { map[n] = .spotlight }
        for n in ["backupd", "backupd-helper", "TimeMachine"] { map[n] = .timeMachine }
        for n in ["photolibraryd", "photoanalysisd", "mediaanalysisd", "cloudphotod",
                  "PhotosReliveWidget", "com.apple.CloudPhotosConfiguration"] { map[n] = .photos }
        for n in ["QuickLookUIService", "QuickLookSatellite", "quicklookd",
                  "com.apple.quicklook.ThumbnailsAgent", "ThumbnailExtension"] { map[n] = .quickLook }
        for n in ["fseventsd", "revisiond", "systemmigrationd", "AMPLibraryAgent", "AMPDevicesAgent",
                  "com.apple.amp.devicesui", "diskimagesiod", "diskimages-helper", "storagekitd",
                  "deleted", "filecoordinationd", "lsd", "iconservicesagent", "syspolicyd"] { map[n] = .systemService }
        for n in ["zsh", "bash", "sh", "fish", "tcsh", "csh", "ksh", "dash", "login"] { map[n] = .shell }
        for n in ["kernel_task", "launchd", "WindowServer", "loginwindow", "diskarbitrationd",
                  "securityd", "opendirectoryd", "configd", "notifyd", "logd", "UserEventAgent",
                  "kextd", "kernelmanagerd", "Finder"] { map[n] = .protected }
        return map
    }()

    public static func role(of name: String, pid: pid_t) -> ProcessRole {
        if pid <= 1 { return .protected }
        return roles[name] ?? .other
    }

    /// Whether Unmount Bar may end it. Finder is protected: it holds a volume
    /// only for the moment it takes to show it, and ending it closes every
    /// window the user has open.
    public static func mayTerminate(name: String, pid: pid_t) -> Bool {
        role(of: name, pid: pid) != .protected && pid != getpid()
    }

    /// The name to show for a process that is not an app with its own name.
    public static func friendlyName(for role: ProcessRole, name: String) -> String {
        switch role {
        case .spotlight: String(localized: "Spotlight (search indexing)", bundle: .app)
        case .timeMachine: String(localized: "Time Machine", bundle: .app)
        case .photos: String(localized: "Photos (library analysis)", bundle: .app)
        case .quickLook: String(localized: "Quick Look (previews)", bundle: .app)
        case .shell: String(localized: "Terminal", bundle: .app)
        case .systemService, .protected, .other: name
        }
    }

    /// One line on what the process is doing with the disk and what ending
    /// it means.
    public static func explanation(for role: ProcessRole) -> String? {
        switch role {
        case .spotlight: String(localized: "Indexing the disk for search. It starts again by itself.", bundle: .app)
        case .timeMachine: String(localized: "Backing up. The backup will be stopped.", bundle: .app)
        case .photos: String(localized: "Working with a photo library on the disk.", bundle: .app)
        case .quickLook: String(localized: "Making previews of files on the disk.", bundle: .app)
        case .systemService: String(localized: "macOS background service. It starts again by itself.", bundle: .app)
        case .shell: String(localized: "A Terminal window is open in a folder on the disk.", bundle: .app)
        case .protected: String(localized: "Part of macOS. It cannot be ended.", bundle: .app)
        case .other: nil
        }
    }
}
