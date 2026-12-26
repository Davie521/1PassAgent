import Darwin
import Foundation

public typealias Environment = [String: String]

func systemFailure(_ what: String, _ code: Int32 = errno) -> Failure {
    Failure(.unavailable, "\(what)失败：\(String(cString: strerror(code)))。")
}

/// Owns one file descriptor.
final class Descriptor {
    private(set) var raw: Int32

    init(_ raw: Int32) { self.raw = raw }
    deinit { close() }

    func close() {
        if raw >= 0 { Darwin.close(raw) }
        raw = -1
    }

    /// Move a new descriptor out of the range children use, and close it on exec.
    static func adopting(_ fd: Int32, _ what: String) throws -> Descriptor {
        guard fd >= 0 else { throw systemFailure(what) }
        let high = fcntl(fd, F_DUPFD_CLOEXEC, 20)
        let code = errno
        Darwin.close(fd)
        guard high >= 0 else { throw systemFailure(what, code) }
        return Descriptor(high)
    }

    static func pipe() throws -> (read: Descriptor, write: Descriptor) {
        var ends: [Int32] = [-1, -1]
        guard Darwin.pipe(&ends) == 0 else { throw systemFailure("创建管道") }
        let read = try adopting(ends[0], "创建管道")
        return (read, try adopting(ends[1], "创建管道"))
    }

    static func null() throws -> Descriptor {
        try adopting(open("/dev/null", O_RDWR), "打开 /dev/null")
    }
}

// MARK: - Child processes

struct Launch {
    var path: String
    var arguments: [String]
    var environment: Environment
    /// Child descriptor to ours. Everything else is closed.
    var descriptors: [Int32: Int32] = [:]
    var newSession = false
    /// argv[0], when it should differ from the path.
    var name: String?
}

private func withCStrings<T>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> T) -> T {
    let copies = strings.map { strdup($0) }
    defer { copies.forEach { free($0) } }
    return body(copies + [nil])
}

func spawn(_ launch: Launch) throws -> pid_t {
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
    }
    for (child, ours) in launch.descriptors {
        if child == ours {
            posix_spawn_file_actions_addinherit_np(&actions, ours)
        } else {
            posix_spawn_file_actions_adddup2(&actions, ours, child)
        }
    }
    var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
    if launch.newSession { flags |= POSIX_SPAWN_SETSID }
    posix_spawnattr_setflags(&attributes, Int16(flags))
    var signals = sigset_t()
    sigfillset(&signals)
    posix_spawnattr_setsigdefault(&attributes, &signals)
    sigemptyset(&signals)
    posix_spawnattr_setsigmask(&attributes, &signals)

    var pid: pid_t = 0
    let code = withCStrings([launch.name ?? launch.path] + launch.arguments) { argv in
        withCStrings(launch.environment.map { "\($0.key)=\($0.value)" }) { envp in
            posix_spawn(&pid, launch.path, &actions, &attributes, argv, envp)
        }
    }
    guard code == 0 else { throw systemFailure("启动 \((launch.path as NSString).lastPathComponent)", code) }
    return pid
}

/// Exit status in shell convention, or nil while the child is still running.
func reap(_ pid: pid_t, wait: Bool = false) -> Int32? {
    var status: Int32 = 0
    var result: pid_t
    repeat { result = waitpid(pid, &status, wait ? 0 : WNOHANG) } while result < 0 && errno == EINTR
    guard result != 0 else { return nil }
    guard result == pid else { return 127 }
    let signal = status & 0x7f
    return signal == 0 ? (status >> 8) & 0xff : 128 + signal
}

func terminate(_ pid: pid_t) {
    kill(pid, SIGTERM)
    for _ in 0..<40 {
        if reap(pid) != nil { return }
        usleep(25_000)
    }
    kill(pid, SIGKILL)
    _ = reap(pid, wait: true)
}

struct Capture {
    enum End: Equatable { case exited(Int32), timedOut, interrupted }
    var end: End
    var output = Data()
    var outputTruncated = false
    var diagnostics = Data()
}

/// Run a child to completion and keep its output in memory only.
func capture(
    _ launch: Launch, input: Data?, limit: TimeInterval, shouldStop: () -> Bool
) throws -> Capture {
    let output = try Descriptor.pipe(), errors = try Descriptor.pipe(), null = try Descriptor.null()
    let feed = try input.map { _ in try Descriptor.pipe() }
    var launch = launch
    launch.descriptors = [0: feed?.read.raw ?? null.raw, 1: output.write.raw, 2: errors.write.raw]
    let pid = try spawn(launch)
    output.write.close()
    errors.write.close()
    feed?.read.close()
    for end in [output.read, errors.read, feed?.write].compactMap({ $0 }) {
        _ = fcntl(end.raw, F_SETFL, O_NONBLOCK)
    }

    var result = Capture(end: .interrupted)
    var pending = input ?? Data()
    let deadline = Date().addingTimeInterval(limit)
    var drainUntil: Date?

    func drain(_ end: Descriptor, into data: inout Data, cap: Int) -> Bool {
        var truncated = false
        var block = [UInt8](repeating: 0, count: 65_536)
        while end.raw >= 0 {
            let count = read(end.raw, &block, block.count)
            if count > 0 {
                let retained = min(count, cap - data.count)
                if retained < count { truncated = true }
                data.append(contentsOf: block.prefix(retained))
            } else {
                if count == 0 || (errno != EAGAIN && errno != EINTR) { end.close() }
                break
            }
        }
        return truncated
    }

    while true {
        if let feed, feed.write.raw >= 0 {
            if pending.isEmpty {
                feed.write.close()
            } else {
                let sent = pending.withUnsafeBytes { write(feed.write.raw, $0.baseAddress, $0.count) }
                if sent > 0 { pending.removeFirst(sent) } else if errno != EAGAIN && errno != EINTR { feed.write.close() }
            }
        }
        if drain(output.read, into: &result.output, cap: 8 << 20) { result.outputTruncated = true }
        _ = drain(errors.read, into: &result.diagnostics, cap: 64 << 10)

        if let until = drainUntil {
            // The child is gone. A grandchild may still hold the pipe, so do not wait for it forever.
            if (output.read.raw < 0 && errors.read.raw < 0) || Date() > until { return result }
        } else if let status = reap(pid) {
            result.end = .exited(status)
            drainUntil = Date().addingTimeInterval(0.5)
            continue
        } else if shouldStop() || Date() > deadline {
            result.end = Date() > deadline ? .timedOut : .interrupted
            terminate(pid)
            return result
        }

        var waits = [output.read, errors.read].filter { $0.raw >= 0 }
            .map { pollfd(fd: $0.raw, events: Int16(POLLIN), revents: 0) }
        if let feed, feed.write.raw >= 0 {
            waits.append(pollfd(fd: feed.write.raw, events: Int16(POLLOUT), revents: 0))
        }
        poll(&waits, nfds_t(waits.count), 25)
    }
}

// MARK: - Local sockets

enum LocalSocket {
    private static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure(.unavailable, "主目录路径太长，无法创建本地套接字。")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func listen(at path: String) throws -> Descriptor {
        let server = try Descriptor.adopting(socket(AF_UNIX, SOCK_STREAM, 0), "创建套接字")
        let mask = umask(0o177)
        defer { umask(mask) }
        guard try withAddress(path, { bind(server.raw, $0, $1) }) == 0,
              Darwin.listen(server.raw, SOMAXCONN) == 0 else { throw systemFailure("监听套接字") }
        return server
    }

    /// Nil when nobody is listening.
    static func connect(to path: String) throws -> Descriptor? {
        let client = try Descriptor.adopting(socket(AF_UNIX, SOCK_STREAM, 0), "创建套接字")
        guard try withAddress(path, { Darwin.connect(client.raw, $0, $1) }) == 0 else {
            if errno == ENOENT || errno == ECONNREFUSED { return nil }
            throw systemFailure("连接任务进程")
        }
        guard isSameUser(client.raw) else { throw Failure(.unavailable, "任务套接字属于其他用户。") }
        return client
    }

    static func inode(_ path: String) -> ino_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_ino : nil
    }

    static func isSameUser(_ fd: Int32) -> Bool {
        var user = uid_t(), group = gid_t()
        return getpeereid(fd, &user, &group) == 0 && user == getuid()
    }

    static func isClosedByPeer(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR)
    }
}

/// Length-prefixed messages over a stream socket.
enum Frame {
    static let limit = 1 << 20

    /// Return an explicit failure frame rather than silently closing on large directories.
    static func encodeReply(_ reply: Reply) throws -> Data {
        let encoder = JSONEncoder()
        let bytes = try encoder.encode(reply)
        guard bytes.count > limit else { return bytes }
        let failure: Failure
        if case .written = reply {
            failure = Failure(.uncertain, "写入回执过大，请先核实，不要直接重做。")
        } else {
            failure = Failure(.unavailable, "结果超过本机消息上限，未交付。请缩小请求范围。")
        }
        return try encoder.encode(Reply.failed(failure))
    }

    static func send(_ data: Data, to fd: Int32) throws {
        guard data.count <= limit else { throw Failure(.usage, "请求太大。") }
        var bytes = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) }
        bytes.append(data)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + offset, $0.count - offset, 0) }
            if sent > 0 { offset += sent } else if errno != EINTR { throw systemFailure("发送请求") }
        }
    }

    /// Nil when the other side closed without sending a complete message.
    static func receive(from fd: Int32, within seconds: Int) -> Data? {
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        func exactly(_ count: Int) -> Data? {
            var data = Data(count: count)
            var offset = 0
            while offset < count {
                let got = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + offset, count - offset, 0) }
                if got > 0 { offset += got } else if got == 0 || errno != EINTR { return nil }
            }
            return data
        }
        guard let head = exactly(4) else { return nil }
        let size = Int(head.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard size > 0, size <= Frame.limit else { return nil }
        return exactly(size)
    }
}
