import Darwin
import Foundation

/// Runs the program the user trusts with a few extra variables, and keeps their values out of its output.
public enum ProgramRunner {
    /// Names that would change how programs load code or which account they use.
    private static let reserved = ["PATH", "HOME", "SHELL", "USER", "TMPDIR", "ENV", "BASH_ENV", "ZDOTDIR",
                                   "NODE_OPTIONS", "PYTHONSTARTUP", "PYTHONPATH", "PERL5OPT", "RUBYOPT",
                                   "OP_SERVICE_ACCOUNT_TOKEN", "CODEX_THREAD_ID", "CLAUDE_CODE_SESSION_ID", "TERM_SESSION_ID"]
    /// FIONREAD, which Swift does not import.
    private static let bytesAvailable: UInt = 0x4004_667f
    private static let reservedPrefixes = ["DYLD_", "LD_", "ONEPASSAGENT_", "OP_SESSION", "OP_CONNECT_"]

    public static func checkVariable(_ name: String) throws {
        let letters = name.unicodeScalars
        guard let first = letters.first, first.isASCII, first.properties.isAlphabetic || first == "_",
              letters.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "_") }) else {
            throw Failure(.usage, "变量名“\(name)”无效。")
        }
        guard !reserved.contains(name), !reservedPrefixes.contains(where: name.hasPrefix) else {
            throw Failure(.usage, "变量 \(name) 会改变程序的加载方式或账户，不能用来注入密钥。")
        }
    }

    /// Absolute path of the program. A relative PATH entry could be planted by a project, so those are skipped.
    public static func locate(_ name: String, environment: Environment, directory: String) throws -> String {
        guard !name.isEmpty else { throw Failure(.usage, "请在 -- 后面写明要运行的程序。") }
        let candidates = name.contains("/")
            ? [URL(fileURLWithPath: name, relativeTo: URL(fileURLWithPath: directory, isDirectory: true)).standardizedFileURL.path]
            : (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/\(name)" }
        for path in candidates {
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(path, X_OK) == 0 else { continue }
            _ = try ProgramIdentity(path: path)
            return path
        }
        throw Failure(.usage, "找不到可运行的程序 \(name)。")
    }

    /// Returns the program's own exit status.
    public static func run(
        _ path: String, name: String, arguments: [String], environment: Environment, values: Environment,
        identity: ProgramIdentity, didLaunch: () -> Void = {}
    ) throws -> Int32 {
        let output = try Descriptor.pipe(), errors = try Descriptor.pipe()
        var inherited = environment
        for key in environment.keys where key == "OP_SERVICE_ACCOUNT_TOKEN" || key.hasPrefix("OP_SESSION") || key.hasPrefix("OP_CONNECT_") {
            inherited[key] = nil
        }
        let launch = Launch(
            path: identity.resolvedPath, arguments: arguments, environment: inherited.merging(values) { $1 },
            descriptors: [0: 0, 1: output.write.raw, 2: errors.write.raw], name: name)
        try identity.verify(path: path)
        let pid = try spawn(launch)
        output.write.close()
        errors.write.close()
        didLaunch()

        let signals = [SIGINT, SIGTERM, SIGHUP, SIGQUIT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { if number == SIGTERM || !isInForeground(pid) { kill(pid, number) } }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }

        let hasExited = Flag()
        let prototype = StreamMasker(values.values)
        let pumps = DispatchGroup()
        for (source, target) in [(output.read, STDOUT_FILENO), (errors.read, STDERR_FILENO)] {
            pumps.enter()
            Thread.detachNewThread {
                var masker = prototype
                var block = [UInt8](repeating: 0, count: 65_536)
                // After the program has exited, its remaining output is what is in the pipe right now. A
                // background process it left behind may keep the pipe open and is not waited for.
                var remaining: Int?
                while remaining.map({ $0 > 0 }) ?? true {
                    if remaining == nil, hasExited.isSet {
                        var available: Int32 = 0
                        _ = ioctl(source.raw, bytesAvailable, &available)
                        remaining = Int(available)
                        continue
                    }
                    var wait = pollfd(fd: source.raw, events: Int16(POLLIN), revents: 0)
                    guard poll(&wait, 1, 50) > 0 else { continue }
                    let count = read(source.raw, &block, block.count)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { break }
                    remaining = remaining.map { $0 - count }
                    guard writeAll(masker.push(Data(block[0..<count])), to: target) else { break }
                }
                _ = writeAll(masker.finish(), to: target)
                // If nobody reads any more, the program has to notice, as it would without this tool.
                source.close()
                pumps.leave()
            }
        }
        let status = reap(pid, wait: true) ?? 1
        // Output may still pass through a filter the program started. After a moment, take what has arrived.
        _ = pumps.wait(timeout: .now() + 1)
        hasExited.set()
        pumps.wait()
        return status
    }

    /// In a terminal, Ctrl-C reaches the program directly, and passing it on would interrupt it twice. A
    /// program that made a process group of its own does not get it.
    private static func isInForeground(_ pid: pid_t) -> Bool {
        let terminal = open("/dev/tty", O_RDONLY | O_CLOEXEC)
        guard terminal >= 0 else { return false }
        defer { close(terminal) }
        return tcgetpgrp(terminal) == getpgid(pid)
    }

    private final class Flag {
        private let lock = NSLock()
        private var value = false

        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }

        func set() { lock.lock(); value = true; lock.unlock() }
    }

    /// False when the reader is gone.
    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes { write(fd, $0.baseAddress! + offset, $0.count - offset) }
            if sent > 0 { offset += sent } else if errno != EINTR && errno != EAGAIN { return false }
        }
        return true
    }
}
