import Darwin
import Foundation

/// Task records on disk. They hold names, counts and outcomes, never a field value.
public struct TaskStore {
    /// A stop is remembered this long, so a new task cannot quietly repeat what the user refused.
    static let stopMemory: TimeInterval = 12 * 3600
    private static let recordLifetime: TimeInterval = 24 * 3600

    struct RememberedStop: Codable {
        let id: String, task: String, conversation: String, at: Date, cause: StopCause
        let items: Set<ItemKey>, request: String?
    }

    public let root: URL
    private var tasks: URL { root.appendingPathComponent("tasks") }
    private var run: URL { root.appendingPathComponent("run") }
    private var stops: URL { root.appendingPathComponent("stops.json") }
    public var settings: URL { root.appendingPathComponent("config.json") }

    public init(home: String) throws {
        root = URL(fileURLWithPath: home).appendingPathComponent(".1passagent")
        for directory in [root, tasks, run] { try Self.preparePrivateDirectory(directory.path) }
    }

    static func preparePrivateDirectory(_ path: String) throws {
        if mkdir(path, 0o700) != 0, errno != EEXIST { throw systemFailure("创建目录 \(path) ") }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o700 else {
            throw Failure(.unavailable, "\(path) 必须是你本人的目录，权限为 700。请检查后重试。")
        }
    }

    /// Reads only a private regular file, never a link or a pipe.
    static func readPrivateFile(_ path: String) throws -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw systemFailure("读取 \(path) ")
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0 else {
            throw Failure(.unavailable, "\(path) 必须是只有你能读写的普通文件（权限 600）。")
        }
        return try file.readToEnd() ?? Data()
    }

    private func write(_ value: some Encodable, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        let draft = url.path + ".\(getpid()).\(UInt32.random(in: 0...UInt32.max))"
        let fd = open(draft, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemFailure("写入 \(url.path) ") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            guard rename(draft, url.path) == 0 else { throw systemFailure("写入 \(url.path) ") }
        } catch {
            unlink(draft)
            throw error
        }
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard let data = try Self.readPrivateFile(url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let value = try? decoder.decode(type, from: data) else {
            throw Failure(.unavailable, "\(url.path) 的内容无法识别。")
        }
        return value
    }

    func withLock<T>(_ name: String, _ body: () throws -> T) throws -> T {
        let lock = try Descriptor.adopting(
            open(run.appendingPathComponent(name + ".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600), "创建锁文件")
        while flock(lock.raw, LOCK_EX) != 0 {
            guard errno == EINTR else { throw systemFailure("等待锁") }
        }
        return try body()
    }

    // MARK: Tasks

    private func file(_ id: String) throws -> URL {
        guard id.count == 20, id.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }) else {
            throw Failure(.usage, "任务编号无效。")
        }
        return tasks.appendingPathComponent(id + ".json")
    }

    public func create(
        reason: String, conversation: String?, scope: Scope, minutes: Int = 120,
        isSingleUse: Bool = false, approvedRetries: [String] = []
    ) throws -> TaskRecord {
        guard (1...720).contains(minutes) else { throw Failure(.usage, "有效期要在 1 到 720 分钟之间。") }
        let record = TaskRecord(
            id: Self.randomHex(10), reason: reason, conversation: conversation, createdAt: Date(),
            expiresAt: Date().addingTimeInterval(TimeInterval(minutes * 60)), scope: scope,
            isSingleUse: isSingleUse, approvedRetries: approvedRetries)
        try checkEarlierStops(record, nil)
        prune()
        try write(record, to: file(record.id))
        return record
    }

    public func load(_ id: String) throws -> TaskRecord {
        guard let record = try read(TaskRecord.self, from: file(id)) else {
            throw Failure(.usage, "找不到这个任务。它可能属于其他用户，或已被清理。")
        }
        return record
    }

    @discardableResult
    public func update(_ id: String, _ change: (inout TaskRecord) -> Void) throws -> TaskRecord {
        try withLock("tasks") {
            var record = try load(id)
            change(&record)
            try write(record, to: file(id))
            return record
        }
    }

    public func recent() -> [TaskRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: tasks.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }
            .compactMap { try? load(String($0.dropLast(5))) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    private func prune() {
        for record in recent() where Date().timeIntervalSince(record.expiresAt) > Self.recordLifetime {
            if let url = try? file(record.id) { unlink(url.path) }
            unlink(lockPath(record.id))
        }
    }

    /// macOS allows about 100 bytes here. With a long home path the socket moves to the private temporary
    /// folder the system keeps for each user.
    func socketPath(_ id: String) -> String {
        let path = run.appendingPathComponent(lockName(id)).path
        guard path.utf8.count > 100 else { return path }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        return String(cString: buffer) + "1pa-" + Conversation.digest(root.path) + lockName(id)
    }

    func lockName(_ id: String) -> String { String(id.prefix(12)) }

    private func lockPath(_ id: String) -> String { run.appendingPathComponent(lockName(id) + ".lock").path }

    static func randomHex(_ bytes: Int) -> String {
        (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    // MARK: Stops

    /// The first stop wins. Later ones only repeat it. A task that stops because a sibling was refused shares
    /// that stop, so agreeing once is enough.
    @discardableResult
    func stop(
        _ id: String, _ cause: StopCause, step: String, message: String, job: Job? = nil, sharing original: RememberedStop? = nil
    ) throws -> StopNote {
        let note = StopNote(
            id: original?.id ?? "S-" + Self.randomHex(3), at: original?.at ?? Date(), cause: cause, step: step, message: message)
        var isNew = false
        let record = try update(id) { record in
            guard record.state == .active else { return }
            record.state = .stopped
            record.stop = note
            isNew = true
        }
        if isNew, original == nil, let conversation = record.conversation {
            try withLock("stops") {
                var known = try read([RememberedStop].self, from: stops) ?? []
                known.removeAll { Date().timeIntervalSince($0.at) > Self.stopMemory }
                known.append(RememberedStop(
                    id: note.id, task: id, conversation: conversation, at: note.at, cause: cause,
                    items: job?.itemKeys ?? [], request: job?.requestKey))
                try write(known, to: stops)
            }
        }
        return record.stop ?? note
    }

    /// Changes whenever a stop is added, because the file is replaced as a whole.
    var stopsVersion: ino_t? { LocalSocket.inode(stops.path) }

    private func openStops(for record: TaskRecord) throws -> [RememberedStop] {
        guard let conversation = record.conversation else { return [] }
        let known = (try read([RememberedStop].self, from: stops) ?? []).filter {
            $0.conversation == conversation && Date().timeIntervalSince($0.at) < Self.stopMemory
        }
        // Agreeing to one stop also settles earlier ones for the same items, and nothing else.
        let agreed = known.filter { record.approvedRetries.contains($0.id) }
        return known.filter { stop in
            stop.task != record.id && !agreed.contains { other in
                other.id == stop.id || (other.at >= stop.at && !stop.items.isEmpty && stop.items.isSubset(of: other.items))
            }
        }
    }

    /// Something the user refused elsewhere in this chat that this job would ask for again.
    func refusal(of job: Job, for record: TaskRecord) throws -> RememberedStop? {
        let wanted = job.itemKeys
        return try openStops(for: record).last { stop in
            stop.cause.needsUser && stop.items.contains { refused in wanted.contains(where: refused.mayBe) }
        }
    }

    /// After a refusal, no new task in the same chat may ask 1Password for anything, and no task of any age
    /// may ask for the same items. A read that merely failed blocks only the identical request, so a
    /// corrected name still works.
    func checkEarlierStops(_ record: TaskRecord, _ job: Job?) throws {
        let blocking = try job.flatMap { try refusal(of: $0, for: record) } ?? openStops(for: record).last { stop in
            stop.cause.needsUser ? record.createdAt > stop.at : job != nil && stop.request == job?.requestKey
        }
        guard let blocking else { return }
        throw Failure(.stopped, "这个对话里的上一次请求已停止（\(blocking.cause.label)），没有再次访问 1Password。"
            + "请先询问用户。用户明确同意后，加上 --retry-approved \(blocking.id)。")
    }
}
