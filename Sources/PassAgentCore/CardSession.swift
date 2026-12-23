import Darwin
import Foundation

/// Names for the user's eyes. No field names, values, arguments or full commands.
struct CardContent: Codable {
    var reason: String
    var action: String
    var project: String
    var vault: String
    var item: String
    var target: String
}

/// The purpose card for one job. It shows itself only next to a new 1Password prompt that clearly belongs
/// to this job, and reports what it saw.
final class CardSession {
    private let pid: pid_t
    private let events: Descriptor
    private var hasExited = false
    private var lines: [String] = []

    init(path: String, content: CardContent, environment: Environment) throws {
        let input = try Descriptor.pipe(), output = try Descriptor.pipe(), null = try Descriptor.null()
        pid = try spawn(Launch(
            path: path, arguments: [String(getpid())], environment: environment,
            descriptors: [0: input.read.raw, 1: output.write.raw, 2: null.raw]))
        events = output.read
        input.read.close()
        output.write.close()
        let data = try JSONEncoder().encode(content)
        _ = data.withUnsafeBytes { write(input.write.raw, $0.baseAddress, $0.count) }
        input.write.close()

        var wait = pollfd(fd: events.raw, events: Int16(POLLIN), revents: 0)
        if poll(&wait, 1, 5000) == 1 { readLines() }
        guard lines.first == "ready", isRunning else {
            finish()
            throw Failure(.unavailable, "用途卡没有就绪，因此没有访问 1Password。请运行 1passagent doctor 检查。")
        }
        _ = fcntl(events.raw, F_SETFL, O_NONBLOCK)
    }

    deinit { finish() }

    private func readLines() {
        var block = [UInt8](repeating: 0, count: 4096)
        let count = read(events.raw, &block, block.count)
        guard count > 0 else { return }
        lines += String(decoding: block[0..<count], as: UTF8.self).split(separator: "\n").map(String.init)
    }

    var isRunning: Bool {
        if !hasExited, reap(pid) != nil { hasExited = true }
        return !hasExited
    }

    /// Prompts that could be attributed to this job, and windows that could not.
    @discardableResult
    func finish() -> (seen: Int, unclear: Int) {
        guard events.raw >= 0 else { return (0, 0) }
        if isRunning { terminate(pid) }
        hasExited = true
        readLines()
        events.close()
        return (lines.filter { $0 == "prompt" }.count, lines.filter { $0 == "unclear" }.count)
    }
}
