import AppKit
import UnmountBarCore

/// What a click on a drive asks of Finder.
@MainActor
enum Finder {
    /// Opens the drive's first volume in a Finder window, as a click on a
    /// disk in Finder's sidebar does.
    static func open(_ paths: [String]) {
        guard let path = paths.first else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    /// Finder's Get Info window for each volume. There is no API for it but
    /// Finder's own scripting: macOS asks once whether Unmount Bar may
    /// control Finder. The paths go in as arguments, never into the script.
    static func showInfo(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        Task.detached {
            _ = await Tool.run("/usr/bin/osascript", infoArguments(paths))
        }
    }

    /// The aliases are made outside Finder's block: inside it, `POSIX file`
    /// would be Finder's to resolve.
    nonisolated static let infoScript = """
        on run argv
            set targets to {}
            repeat with p in argv
                set end of targets to (POSIX file (p as text)) as alias
            end repeat
            tell application "Finder"
                activate
                repeat with t in targets
                    open information window of t
                end repeat
            end tell
        end run
        """

    nonisolated static func infoArguments(_ paths: [String]) -> [String] {
        infoScript.split(separator: "\n").flatMap { ["-e", String($0)] } + paths
    }
}
