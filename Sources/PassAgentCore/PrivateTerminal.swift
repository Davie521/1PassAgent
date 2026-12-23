import Darwin
import Foundation

/// 1Password ties an authorization to a terminal and its start time. The broker is a session leader, so
/// one terminal of its own keeps all reads of a task together and every other task apart.
///
/// The CLI also uses its terminal to ask questions, for example which account to use, and then waits.
/// Nobody can answer here, so a question has to end the call instead of using up the time limit.
final class PrivateTerminal {
    private let master: Descriptor
    private let slave: Descriptor
    private let lock = NSLock()
    private var shown = Data()
    private var lastOutput = Date()

    init() throws {
        master = try Descriptor.adopting(posix_openpt(O_RDWR | O_NOCTTY), "创建终端")
        guard grantpt(master.raw) == 0, unlockpt(master.raw) == 0, let name = ptsname(master.raw) else {
            throw systemFailure("创建终端")
        }
        slave = try Descriptor.adopting(open(name, O_RDWR), "打开终端")
        guard ioctl(slave.raw, TIOCSCTTY, 0) == 0 else { throw systemFailure("绑定终端") }

        // Keep reading, so nothing that writes to the terminal can block. Never block in this read:
        // closing a terminal that another thread is reading hangs in the kernel, and not even SIGKILL ends it.
        _ = fcntl(master.raw, F_SETFL, O_NONBLOCK)
        Thread.detachNewThread { [weak self] in
            while let self, self.collect() { usleep(50_000) }
        }
    }

    private func collect() -> Bool {
        var block = [UInt8](repeating: 0, count: 4096)
        let count = read(master.raw, &block, block.count)
        guard count > 0 else { return count < 0 && (errno == EAGAIN || errno == EINTR) }
        lock.lock()
        defer { lock.unlock() }
        if shown.count < 16_384 { shown.append(contentsOf: block[0..<count]) }
        lastOutput = Date()
        return true
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        shown = Data()
    }

    /// What the CLI is asking, once it has gone quiet. A prompt leaves its last line open. A menu may not,
    /// so any other text counts after a longer silence.
    var question: String? {
        lock.lock()
        defer { lock.unlock() }
        guard !shown.isEmpty else { return nil }
        let silence = Date().timeIntervalSince(lastOutput)
        guard silence > (shown.last == 10 ? 3 : 0.3) else { return nil }
        return String(decoding: shown, as: UTF8.self)
    }
}
