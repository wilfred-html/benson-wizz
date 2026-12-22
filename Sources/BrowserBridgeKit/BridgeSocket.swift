import Darwin
import Foundation

/// The local channel between the native messaging host and the Benson app: a Unix domain socket in a
/// folder only the user can open (0700), itself readable and writable only by the user (0600). The app
/// also checks that each peer runs as the same user.
public enum BridgeSocket {
    /// Overrides the socket path, for tests. The browser passes its environment on to the host.
    public static let pathEnvironmentKey = "BENSON_BROWSER_SOCKET"
    /// `sun_path` holds 104 bytes including the terminating zero.
    public static let maxPathBytes = 103

    public enum SocketError: Error, Equatable {
        case pathTooLong
        case unsafeDirectory(String)
        case system(String, Int32)
    }

    /// The user's home folder from the account database (not `$HOME`, which a parent process can change).
    public static func homeDirectory() -> String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }

    /// `~/Library/Application Support/Benson/Browser/bridge.sock`, or the per-user temporary folder when the
    /// home folder path is too long for a socket address.
    public static func defaultPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let custom = environment[pathEnvironmentKey], !custom.isEmpty {
            return custom
        }
        let preferred = homeDirectory() + "/Library/Application Support/Benson/Browser/bridge.sock"
        if preferred.utf8.count <= maxPathBytes { return preferred }
        return userTemporaryDirectory() + "benson-browser.sock"
    }

    /// The per-user temporary folder (`/var/folders/.../T/`), private to the user.
    public static func userTemporaryDirectory() -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        if n > 0 && n <= buffer.count {
            let bytes = buffer.prefix(n - 1).map { UInt8(bitPattern: $0) }
            let dir = String(decoding: bytes, as: UTF8.self)
            return dir.hasSuffix("/") ? dir : dir + "/"
        }
        return NSTemporaryDirectory()
    }

    /// Creates the socket's folder with mode 0700 and refuses a folder that is a link or owned by someone else.
    public static func prepareDirectory(for socketPath: String) throws {
        let dir = (socketPath as NSString).deletingLastPathComponent
        if mkdir(dir, 0o700) != 0 && errno != EEXIST {
            // Parents first (Application Support/Benson may not exist yet).
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var st = stat()
        guard lstat(dir, &st) == 0 else { throw SocketError.system("lstat", errno) }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw SocketError.unsafeDirectory("not a folder") }
        guard st.st_uid == getuid() else { throw SocketError.unsafeDirectory("owned by another user") }
        if (st.st_mode & 0o077) != 0 {
            guard chmod(dir, 0o700) == 0 else { throw SocketError.system("chmod", errno) }
        }
    }

    private static func address(for path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPathBytes else { throw SocketError.pathTooLong }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    /// Binds and listens at `path` (replacing a stale socket file), mode 0600.
    public static func listen(at path: String, backlog: Int32 = 16) throws -> Int32 {
        try prepareDirectory(for: path)
        var addr = try address(for: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.system("socket", errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == getuid() else {
                close(fd)
                throw SocketError.unsafeDirectory("something else is at the socket path")
            }
            unlink(path)
        }
        // Created with no access for anyone else; then 0600 for the user.
        let oldMask = umask(0o177)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)
        guard bound == 0 else {
            let err = errno
            close(fd)
            throw SocketError.system("bind", err)
        }
        chmod(path, 0o600)
        guard Darwin.listen(fd, backlog) == 0 else {
            let err = errno
            close(fd)
            unlink(path)
            throw SocketError.system("listen", err)
        }
        return fd
    }

    /// Connects to `path`. nil when nothing listens there (the app is not running).
    public static func connect(to path: String) -> Int32? {
        guard var addr = try? address(for: path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else {
            close(fd)
            return nil
        }
        setNoSigPipe(fd)
        return fd
    }

    /// Writing to a closed socket returns EPIPE instead of killing the process.
    public static func setNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// The user id of the process at the other end of a connected Unix socket.
    public static func peerUID(_ fd: Int32) -> uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }

    /// The process id at the other end of a connected Unix socket (`LOCAL_PEERPID`).
    public static func peerPID(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        // SOL_LOCAL (0) and LOCAL_PEERPID (0x002) from <sys/un.h>.
        guard getsockopt(fd, 0, 0x002, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }

    /// The parent of `pid`, from the kernel's process table.
    public static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        return parent > 0 ? parent : nil
    }
}
