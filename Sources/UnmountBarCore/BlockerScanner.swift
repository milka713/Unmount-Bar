import Darwin
import Foundation

/// A file a process has open on the volume.
public struct OpenFile: Sendable, Hashable {
    public let path: String
    public let isWritable: Bool
}

/// A process that keeps a volume from being unmounted.
public struct Blocker: Sendable, Hashable, Identifiable {
    public var id: pid_t { pid }
    public let pid: pid_t
    /// Executable name, such as `mds_stores` or `Preview`.
    public let name: String
    /// Full executable path, when it can be read.
    public let path: String?
    /// The process runs as another user (usually root), so only an
    /// administrator can end it.
    public let isPrivileged: Bool
    /// Open files on the volume, up to a few, writable ones first. Empty
    /// when they could not be read (another user's process).
    public let files: [OpenFile]
    /// Its working directory is on the volume (a Terminal window `cd`'d there).
    public let hasWorkingDirectory: Bool
    /// DiskArbitration named it as the dissenter of the last unmount.
    public var isDissenter: Bool

    public var isWriting: Bool { files.contains(where: \.isWritable) }

    public init(pid: pid_t, name: String, path: String?, isPrivileged: Bool, files: [OpenFile],
                hasWorkingDirectory: Bool, isDissenter: Bool) {
        self.pid = pid
        self.name = name
        self.path = path
        self.isPrivileged = isPrivileged
        self.files = files
        self.hasWorkingDirectory = hasWorkingDirectory
        self.isDissenter = isDissenter
    }
}

/// Finds the processes holding a volume through libproc, the kernel
/// interface `lsof` and `fuser` use. It reads process tables only, never
/// the disk.
///
/// Without root it sees only the current user's processes. Root's (Spotlight,
/// Time Machine) show up only when DiskArbitration names one as the
/// dissenter.
public enum BlockerScanner {
    /// `FWRITE` from <sys/fcntl.h>, which Swift does not import.
    static let fileWrite: UInt32 = 0x0002
    static let maxFiles = 5

    /// The processes with references on the volumes: open files, working
    /// directories and mapped files. Watchers (`O_EVTONLY`, as Finder's) are
    /// left out, since they do not block an unmount.
    public static func scan(mountPaths: [String], dissenter: pid_t? = nil) -> [Blocker] {
        let me = getpid()
        var seen = Set<pid_t>()
        var result: [Blocker] = []
        for mount in mountPaths {
            var st = stat()
            guard stat(mount, &st) == 0 else { continue }
            for pid in pids(onVolume: mount) where pid > 0 && pid != me && !seen.contains(pid) {
                seen.insert(pid)
                if let b = describe(pid: pid, device: st.st_dev, isDissenter: pid == dissenter) {
                    result.append(b)
                }
            }
        }
        if let d = dissenter, d > 0, d != me, !seen.contains(d),
           let b = describe(pid: d, device: nil, isDissenter: true) {
            result.append(b)
        }
        // Dissenter first, then writers, then by name.
        return result.sorted {
            if $0.isDissenter != $1.isDissenter { return $0.isDissenter }
            if $0.isWriting != $1.isWriting { return $0.isWriting }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    public static func pids(onVolume path: String) -> [pid_t] {
        let flags = UInt32(PROC_LISTPIDSPATH_PATH_IS_VOLUME | PROC_LISTPIDSPATH_EXCLUDE_EVTONLY)
        let needed = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, flags, nil, 0)
        guard needed > 0 else { return [] }
        // Room for processes started between the two calls.
        var buffer = [pid_t](repeating: 0, count: Int(needed) / MemoryLayout<pid_t>.size + 64)
        let bytes = buffer.withUnsafeMutableBytes {
            proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, flags, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { return [] }
        return Array(buffer.prefix(Int(bytes) / MemoryLayout<pid_t>.size)).filter { $0 > 0 }
    }

    /// What a process holds on the device. Nil if it is gone.
    public static func describe(pid: pid_t, device: dev_t?, isDissenter: Bool) -> Blocker? {
        guard let path = executablePath(pid) ?? shortName(pid) else { return nil }
        let name = shortName(pid).flatMap { $0.isEmpty ? nil : $0 } ?? (path as NSString).lastPathComponent
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        let readable = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size
        let privileged = !readable || info.pbsi_uid != getuid()

        var files: [OpenFile] = []
        var cwd = false
        if !privileged, let device {
            files = openFiles(pid: pid, device: device)
            cwd = workingDirectoryIsOn(device: device, pid: pid)
        }
        return Blocker(pid: pid, name: displayName(executable: path, short: name), path: path.hasPrefix("/") ? path : nil,
                       isPrivileged: privileged, files: files, hasWorkingDirectory: cwd, isDissenter: isDissenter)
    }

    /// The bundle name for an app (`Preview` rather than its executable's
    /// name), else the executable's.
    static func displayName(executable: String, short: String) -> String {
        let file = (executable as NSString).lastPathComponent
        return file.isEmpty ? short : file
    }

    public static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    public static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard n > 0 else { return nil }
        return decode(buffer)
    }

    static func shortName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let n = proc_name(pid, &buffer, UInt32(buffer.count))
        guard n > 0 else { return nil }
        return decode(buffer)
    }

    static func openFiles(pid: pid_t, device: dev_t) -> [OpenFile] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let bytes = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0 else { return [] }
        var result: [OpenFile] = []
        let wanted = UInt32(bitPattern: device)
        for fd in fds.prefix(Int(bytes) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var vnode = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size,
                  vnode.pvip.vip_vi.vi_stat.vst_dev == wanted else { continue }
            let path = string(fromTuple: vnode.pvip.vip_path)
            result.append(OpenFile(path: path, isWritable: vnode.pfi.fi_openflags & fileWrite != 0))
        }
        // Writable first; each path once.
        var unique: [String: OpenFile] = [:]
        for f in result where unique[f.path]?.isWritable != true { unique[f.path] = f }
        return unique.values.sorted {
            $0.isWritable != $1.isWritable ? $0.isWritable : $0.path < $1.path
        }.prefix(maxFiles).map { $0 }
    }

    static func workingDirectoryIsOn(device: dev_t, pid: pid_t) -> Bool {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return false }
        return info.pvi_cdir.vip_vi.vi_stat.vst_dev == UInt32(bitPattern: device)
    }

    static func decode(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func string<T>(fromTuple tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let chars = raw.bindMemory(to: CChar.self)
            let end = chars.firstIndex(of: 0) ?? chars.count
            return String(decoding: raw.prefix(end), as: UTF8.self)
        }
    }
}
