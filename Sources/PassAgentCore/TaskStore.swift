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
        var loginRequest: String?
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

    /// Use the authoritative task files for admission. Old history can contain many steps;
    /// only active tasks need a full decode to check for overlapping grants.
    private struct AdmissionEntry: Decodable {
        let id: String
        let expiresAt: Date
        let active: TaskRecord?

        private enum Keys: CodingKey { case state, id, expiresAt }

        init(from decoder: Decoder) throws {
            let header = try decoder.container(keyedBy: Keys.self)
            id = try header.decode(String.self, forKey: .id)
            expiresAt = try header.decode(Date.self, forKey: .expiresAt)
            let state = try header.decode(TaskRecord.State.self, forKey: .state)
            active = state == .active ? try TaskRecord(from: decoder) : nil
        }
    }

    public func create(
        reason: String, conversation: String?, scope: Scope, minutes: Int = 120,
        isSingleUse: Bool = false, approvedRetries: [String] = [], agentThreads: [String] = [], environment: Environment = [:],
        selectedSettings: Settings? = nil
    ) throws -> TaskRecord {
        guard (1...720).contains(minutes) else { throw Failure(.usage, "有效期要在 1 到 720 分钟之间。") }
        if scope.sshBinding != nil && (!isSingleUse || !agentThreads.isEmpty || conversation == nil) {
            throw Failure(.scope, "只读 SSH 仅限具有对话标识的独立单次任务。")
        }
        if scope.isWebsiteLogin {
            guard conversation != nil, isSingleUse, agentThreads.isEmpty else {
                throw Failure(.scope, "自动登录限单一对话的一次性任务。")
            }
        } else if scope.allowsOTP && (conversation == nil || isSingleUse || !agentThreads.isEmpty) {
            throw Failure(.scope, "动态验证码需要独立、有对话标识的手动任务，不允许协作。")
        }
        var record = TaskRecord(
            id: Self.randomHex(10), reason: reason, conversation: conversation, createdAt: Date(),
            expiresAt: Date().addingTimeInterval(TimeInterval(minutes * 60)), scope: scope,
            isSingleUse: isSingleUse, approvedRetries: approvedRetries)
        // A vault chosen by configuration must be bound under that same policy,
        // even if the new policy would still allow an explicit read of the vault.
        let policy: Settings
        if let selectedSettings {
            guard let current = try? Settings.load(settings), current == selectedSettings else {
                throw Failure(.scope, "自动选库后授权配置已变化或无法核实，未创建任务。")
            }
            policy = current
        } else {
            policy = try Settings.load(settings)
        }
        try record.bindPolicy(policy, environment: environment)
        if !agentThreads.isEmpty {
            guard let conversation, !scope.mayWrite, !isSingleUse,
                  !scope.programs.isEmpty || !scope.sites.isEmpty else {
                throw Failure(.usage, "协作任务需要对话标识、只读权限和指定的网站或程序。")
            }
            let ids = try agentThreads.map { thread -> String in
                guard !thread.isEmpty, thread.utf8.count <= 128,
                      thread.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                          (97...122).contains($0) || $0 == 45 || $0 == 95 }) else {
                    throw Failure(.usage, "请指定单个 Codex 对话编号，不能用通配符。")
                }
                return Conversation.digest("CODEX_THREAD_ID=" + thread)
            }
            guard !ids.contains(conversation) else { throw Failure(.usage, "发起对话已在任务中，不用重复添加。") }
            record.agents = Set(ids)
        }
        // Serialize admission with stop publication. Never hold this lock while waiting for the user.
        return try withLock("admission") {
            try checkEarlierStops(record, nil)
            // Do not use best-effort status enumeration for authorization.
            let names = try FileManager.default.contentsOfDirectory(atPath: tasks.path)
            var expired: [String] = []
            let cutoff = Date().addingTimeInterval(-Self.recordLifetime)
            for name in names where name.hasSuffix(".json") {
                let id = String(name.dropLast(5))
                guard let entry = try read(AdmissionEntry.self, from: file(id)), entry.id == id else {
                    throw Failure(.scope, "无法确认已有任务的授权范围，请先核对任务目录。")
                }
                if entry.expiresAt < cutoff { expired.append(id) }
                guard let active = entry.active, !active.isExpired,
                      active.agentCount > 0 || record.agentCount > 0,
                      !active.participants.isDisjoint(with: record.participants) else { continue }
                if scope.discoverPersonal == true || active.scope.discoverPersonal == true || scope.vaults.contains(where: { name in
                    active.scope.vaults.contains { TextRules.isSame(name, $0) || TextRules.isID(name) != TextRules.isID($0) }
                }) {
                    throw Failure(.scope, "参与对话对该库已有进行中的任务。请用 status 核对原任务，勿另开终端或自动重试。")
                }
            }
            for id in expired {
                unlink(try file(id).path)
                unlink(lockPath(id))
            }
            try write(record, to: file(record.id))
            return record
        }
    }

    public func load(_ id: String) throws -> TaskRecord {
        guard let record = try read(TaskRecord.self, from: file(id)) else {
            throw Failure(.usage, "找不到这个任务。它可能属于其他用户，或已被清理。")
        }
        guard record.id == id else { throw Failure(.scope, "任务文件和编号不匹配。") }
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
        try withLock("admission") {
            try publishStop(id, cause, step: step, message: message, job: job, sharing: original)
        }
    }

    private func publishStop(
        _ id: String, _ cause: StopCause, step: String, message: String, job: Job?, sharing original: RememberedStop?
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
        if isNew, !record.participants.isEmpty {
            try withLock("stops") {
                var known = try read([RememberedStop].self, from: stops) ?? []
                known.removeAll { Date().timeIntervalSince($0.at) > Self.stopMemory }
                var loginRequest = original?.loginRequest
                if original == nil, cause == .failed, case .login = job {
                    loginRequest = job?.requestKey
                }
                for member in record.participants where !known.contains(where: { $0.id == note.id && $0.conversation == member }) {
                    known.append(RememberedStop(
                        id: note.id, task: id, conversation: member, at: note.at, cause: cause,
                        items: original?.items ?? job?.itemKeys ?? [], request: original?.request ?? job?.legacyRequestKey,
                        loginRequest: loginRequest))
                }
                try write(known, to: stops)
            }
        }
        guard let saved = record.stop else { throw Failure(.scope, "任务已经结束，无法再停止。") }
        return saved
    }

    /// Changes whenever a stop is added, because the file is replaced as a whole.
    var stopsVersion: ino_t? { LocalSocket.inode(stops.path) }

    private func openStops(for record: TaskRecord) throws -> [RememberedStop] {
        let members = record.participants
        guard !members.isEmpty else { return [] }
        let known = (try read([RememberedStop].self, from: stops) ?? []).filter {
            members.contains($0.conversation) && Date().timeIntervalSince($0.at) < Self.stopMemory
        }
        // Automatic login item keys cover entire vaults. Approving a failed lookup
        // must not also clear a different failure or a refusal in the same vault.
        let agreed = known.filter { record.approvedRetries.contains($0.id) }
        return known.filter { stop in
            stop.task != record.id && !agreed.contains { other in
                if other.id == stop.id { return true }
                // A refusal or timeout requires approval of its own stop ID.
                // Siblings interrupted by that event already share the ID.
                guard !stop.cause.needsUser, !other.cause.needsUser else { return false }
                guard other.at >= stop.at, !stop.items.isEmpty, stop.items.isSubset(of: other.items) else { return false }
                if let request = stop.loginRequest { return request == other.loginRequest }
                return other.loginRequest == nil && stop.request != nil && stop.request == other.request
            }
        }
    }

    /// Something the user refused elsewhere in this chat that this job would ask for again.
    func refusal(of job: Job, for record: TaskRecord) throws -> RememberedStop? {
        try refusal(of: job, among: openStops(for: record))
    }

    private func refusal(of job: Job, among stops: [RememberedStop]) -> RememberedStop? {
        guard !stops.isEmpty else { return nil }
        let wanted = job.itemKeys
        return stops.last { stop in
            stop.cause.needsUser && stop.items.contains { refused in wanted.contains(where: refused.mayBe) }
        }
    }

    /// After a refusal, no new task in the same chat may ask 1Password for anything, and no task of any age
    /// may ask for the same items. A read that merely failed blocks only the identical request, so a
    /// corrected name still works.
    func checkEarlierStops(_ record: TaskRecord, _ job: Job?) throws {
        let stops = try openStops(for: record)
        guard !stops.isEmpty else { return }
        lazy var key = job?.requestKey
        lazy var legacy = job?.legacyRequestKey
        let blocking = job.flatMap { refusal(of: $0, among: stops) } ?? stops.last { stop in
            if stop.cause.needsUser { return record.createdAt > stop.at }
            if let request = stop.loginRequest { return request == key }
            return job != nil && stop.request == legacy
        }
        guard let blocking else { return }
        throw Failure(.stopped, "这个对话里的上一次请求已停止（\(blocking.cause.label)），没有再次访问 1Password。"
            + "请先询问用户。用户明确同意后，加上 --retry-approved \(blocking.id)。")
    }
}
