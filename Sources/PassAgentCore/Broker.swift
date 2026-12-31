import Darwin
import Foundation

/// One short-lived process per task. It owns the terminal 1Password authorizes, runs one CLI call at a
/// time, lets identical requests share it, and stops everything at the first refusal.
/// It keeps no value after the waiting commands have been answered.
public final class Broker {
    static let hello = Data("1passagent".utf8)

    struct Policy {
        let settings: Settings
        let digest: Data

        init(_ store: TaskStore, _ environment: Environment) throws {
            settings = try Settings.load(store.settings)
            digest = try TaskRecord.digest(settings, environment)
        }
    }

    private final class Flight {
        let job: Job, reason: String, project: String
        let policy: Policy
        var result: Result<Reply, Failure>?

        init(_ job: Job, policy: Policy, reason: String, project: String) {
            self.job = job
            self.policy = policy
            self.reason = reason
            self.project = project
        }
    }

    private let store: TaskStore
    private let record: TaskRecord
    private let startup: Policy?
    private let tools: Toolset
    private let environment: Environment
    private var terminal: PrivateTerminal!
    private lazy var secondFactor = SecondFactor(store: store, record: record)
    private lazy var protectedBinding = ProtectedBinding(store: store, record: record)

    private let gate = NSCondition()
    private var flights: [String: Flight] = [:]
    private var queue: [Flight] = []
    private var running: Flight?
    private var halted: StopNote?
    private var isLeaving = false
    private var connections = 0
    private var hasServed = false
    private let born = Date()
    private var lastUse = Date()
    private var seenStops: ino_t?
    private var refusedElsewhere: TaskStore.RememberedStop?

    public init(store: TaskStore, id: String, environment: Environment) throws {
        self.store = store
        self.environment = environment
        record = try store.load(id)
        // Keep a failed snapshot invalid even if the file is restored. Wait
        // for an authenticated participant before stopping a shared grant.
        startup = try? Policy(store, environment)
        tools = Toolset.installed(environment: environment)
    }

    /// Returns when the task ends, stops, expires or is idle. `ready` is told once requests are accepted.
    public func run(ready: Int32) throws {
        terminal = try PrivateTerminal()
        let path = store.socketPath(record.id)
        let server = try LocalSocket.listen(at: path)
        let socket = LocalSocket.inode(path)
        // Nobody is waiting any more if this fails, for example because the command was killed meanwhile.
        guard write(ready, "1", 1) == 1 else {
            unlink(path)
            return
        }
        close(ready)

        let hangup = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signal(SIGTERM, SIG_IGN)
        hangup.setEventHandler { [weak self] in self?.leave() }
        hangup.resume()
        Thread.detachNewThread { [weak self] in self?.work() }

        while !isFinished() {
            var wait = pollfd(fd: server.raw, events: Int16(POLLIN), revents: 0)
            guard poll(&wait, 1, 50) == 1 else { continue }
            guard let connection = try? Descriptor.adopting(accept(server.raw, nil, nil), "接受连接") else { continue }
            locked { connections += 1; hasServed = true }
            Thread.detachNewThread { [weak self] in
                self?.serve(connection)
                connection.close()
                self?.locked { self?.connections -= 1; self?.lastUse = Date() }
            }
        }
        leave()
        // Withdraw first, so a command that arrives now starts a fresh broker. Remove only our own socket,
        // never one that a newer broker has already put in its place.
        _ = try? store.withLock(store.lockName(record.id)) {
            if LocalSocket.inode(path) == socket { unlink(path) }
        }
        server.close()
        // Let a running CLI call be terminated before this process goes away.
        for _ in 0..<60 where locked({ running != nil || connections > 0 }) { usleep(50_000) }
    }

    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        gate.lock()
        defer { gate.broadcast(); gate.unlock() }
        return body()
    }

    private func leave() {
        locked { isLeaving = true }
        // Whatever goes wrong while closing, this process does not outlive its task.
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) { _exit(1) }
    }

    private func isFinished() -> Bool {
        gate.lock()
        defer { gate.unlock() }
        if isLeaving { return true }
        guard connections == 0, running == nil, queue.isEmpty else { return false }
        return halted != nil || record.isExpired
            || (record.isSingleUse && (hasServed || Date().timeIntervalSince(born) > tools.arrivalLimit))
            || Date().timeIntervalSince(lastUse) > tools.idleLimit
    }

    // MARK: Requests

    private func serve(_ connection: Descriptor) {
        guard LocalSocket.isSameUser(connection.raw), (try? Frame.send(Self.hello, to: connection.raw)) != nil,
              let data = Frame.receive(from: connection.raw, within: 10),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { return }
        let reply: Reply
        do {
            reply = try handle(envelope, from: connection)
        } catch {
            reply = .failed(error as? Failure ?? Failure(.unavailable, "任务进程出错。"))
        }
        if let data = try? Frame.encodeReply(reply) { try? Frame.send(data, to: connection.raw) }
    }

    private func handle(_ envelope: Envelope, from connection: Descriptor) throws -> Reply {
        guard envelope.task == record.id else { throw Failure(.scope, "任务编号不符。") }
        switch envelope.control {
        case .ping: return .done
        case .end:
            guard record.conversation == envelope.conversation else { throw Failure(.scope, "仅发起对话可结束任务。") }
            leave()
            return .done
        case .stop:
            guard record.includes(envelope.conversation) else { throw Failure(.scope, "仅参与者可停止任务。") }
            let job = locked { running?.job }
            halt(.cancelled, step: job?.action ?? "等待中", message: "用户要求停止。", job: job)
            return .done
        case nil: break
        }
        guard let job = envelope.job else { throw Failure(.usage, "请求不完整。") }
        try job.checkNames()
        if case .login(let login) = job, login.frameBinding != nil && !record.isSingleUse {
            throw Failure(.scope, "嵌入登录仅允许单次任务。")
        }
        let policy = try authorize(job, caller: envelope.conversation)
        let reason = record.agentCount > 0 || record.scope.allowsOTP ? record.reason : (envelope.reason ?? record.reason)
        let flight = try admit(job, policy: policy, reason: reason, project: envelope.project ?? "")
        return try wait(for: flight, from: connection)
    }

    /// Validate before reserving a protected item, sharing a read or queuing work.
    func authorize(_ job: Job, caller: String?) throws -> Policy {
        let current = try store.load(record.id)
        try current.requireUsable(by: caller)
        guard let policy = startup, current.scope == record.scope, current.recipients == record.recipients,
              policy.digest == record.settingsDigest, policy.digest == current.settingsDigest,
              (try? Settings.load(store.settings)) == policy.settings else {
            let message = "任务进程启动或接收请求时无法核实原授权配置，已停止。"
            halt(.failed, step: "核对授权配置", message: message, job: job)
            throw Failure(.scope, message, cause: .failed)
        }
        let settings = policy.settings
        try current.scope.check(job)
        try current.checkTarget(job)
        try settings.checkAccess(job, in: current.scope, shared: current.agentCount > 0)
        try store.checkEarlierStops(current, job)
        if !current.isSingleUse && current.protectedItem == nil && settings.usesProtectedVault(job) {
            let keys = job.itemKeys
            guard keys.count == 1, let key = keys.first else { throw Failure(.scope, "受保护库任务只能绑定一个条目。") }
            // Two clients can arrive together. Only one first item can claim the terminal.
            let pinned = try store.update(record.id) { task in
                if task.state == .active && task.protectedItem == nil { task.protectedItem = key }
            }
            try pinned.requireUsable(by: caller)
            try pinned.checkPolicy(policy.digest, job: job)
        }
        return policy
    }

    private func tally(_ change: (inout Tally) -> Void) {
        _ = try? store.update(record.id) { change(&$0.tally) }
    }

    /// Join an identical read that has not finished yet, or queue a new one.
    private func admit(_ job: Job, policy: Policy, reason: String, project: String) throws -> Flight {
        gate.lock()
        defer { gate.broadcast(); gate.unlock() }
        if let halted { throw TaskRecord.stopped(halted) }
        guard !isLeaving else { throw Failure(.scope, "这个任务已经结束。") }
        let mergeKey = policy.settings.usesProtectedVault(job) ? nil : job.mergeKey
        let shared = mergeKey.flatMap { flights[$0] }
        tally {
            $0.fieldsAsked += job.fieldsAsked
            if shared != nil { $0.requestsMerged += 1 }
        }
        if let shared { return shared }
        let flight = Flight(job, policy: policy, reason: reason, project: project)
        if let key = mergeKey { flights[key] = flight }
        queue.append(flight)
        return flight
    }

    private func wait(for flight: Flight, from connection: Descriptor) throws -> Reply {
        gate.lock()
        while flight.result == nil {
            gate.wait(until: Date().addingTimeInterval(0.05))
            guard flight.result == nil else { break }
            gate.unlock()
            if LocalSocket.isClosedByPeer(connection.raw) {
                halt(.disconnected, step: flight.job.action, message: "等待结果的命令已退出。", job: flight.job)
            }
            gate.lock()
        }
        let result = flight.result!, stop = halted
        gate.unlock()
        guard case .failure(let failure) = result, let stop, failure.cause != nil, failure.kind != .stopped else {
            if case .failure(let failure) = result, failure.kind == .stopped { throw TaskRecord.stopped(stop) }
            return try result.get()
        }
        throw Failure(failure.kind, failure.message + TaskRecord.advice(stop), cause: failure.cause)
    }

    /// The first refusal, timeout, lost caller or failed read ends the task for every waiting command.
    private func halt(_ cause: StopCause, step: String, message: String, job: Job?) {
        gate.lock()
        defer { gate.broadcast(); gate.unlock() }
        guard halted == nil else { return }
        let note = (try? store.stop(record.id, cause, step: step, message: message, job: job, sharing: refusedElsewhere))
            ?? StopNote(id: "S-000000", at: Date(), cause: cause, step: step, message: message)
        halted = note
        for flight in queue { flight.result = .failure(TaskRecord.stopped(note)) }
        queue.removeAll()
        flights.removeAll()
    }

    /// Why the running job has to stop now, if it has to. A write that has begun is only interrupted by its
    /// own task, because stopping it half-way leaves its result unknown.
    private func interruption(of job: Job, isWriting: Bool) -> Failure? {
        gate.lock()
        let (halted, isLeaving) = (halted, isLeaving)
        gate.unlock()
        if let halted { return TaskRecord.stopped(halted) }
        if isLeaving { return Failure(.scope, "这个任务已经结束。") }
        if record.isExpired && !isWriting { return Failure(.stopped, "任务已过期。", cause: .timedOut) }
        // The user may refuse the same item in a sibling task while this one waits for its own prompt.
        let version = store.stopsVersion
        guard !isWriting, version != seenStops else { return nil }
        seenStops = version
        let refusal: TaskStore.RememberedStop
        do {
            guard let stop = try store.refusal(of: job, for: record) else { return nil }
            refusal = stop
        } catch {
            return Failure(.stopped, "不能核对停止记录。", cause: .failed)
        }
        locked { refusedElsewhere = refusal }
        return Failure(.stopped, "同一对话里对这个条目的请求刚刚停止。", cause: refusal.cause)
    }

    // MARK: The single worker

    private func next() -> Flight? {
        gate.lock()
        defer { gate.unlock() }
        while queue.isEmpty, !isLeaving, halted == nil { gate.wait() }
        guard !isLeaving, halted == nil else {
            for flight in queue { flight.result = .failure(Failure(.scope, "这个任务已经结束。")) }
            queue.removeAll()
            gate.broadcast()
            return nil
        }
        running = queue.removeFirst()
        return running
    }

    private func work() {
        while let flight = next() {
            let job = flight.job
            let settings = flight.policy.settings, policyDigest = flight.policy.digest
            seenStops = nil
            let runner = JobRunner(
                scope: record.scope, settings: settings, tools: tools, environment: environment, terminal: terminal,
                protectedBinding: !record.isSingleUse && settings.usesProtectedVault(job) ? protectedBinding : nil,
                secondFactor: secondFactor, verify: { [self] in
                    let current = try store.load(record.id)
                    try current.requireUsable(by: record.conversation)
                    try current.checkPolicy(policyDigest, job: job)
                    // Unreadable, malformed and changed policies all revoke
                    // the same grant before another call or delivery.
                    guard current.scope == record.scope, current.recipients == record.recipients,
                          (try? Settings.load(store.settings)) == settings else {
                        throw Failure(.scope, "任务范围或本机配置已变化，任务停止。", cause: .failed)
                    }
                    try store.checkEarlierStops(current, job)
                },
                content: CardContent(
                    reason: flight.reason, action: job.action, project: flight.project,
                    vault: Set(job.vaults).sorted().joined(separator: "、"), item: job.items, target: job.target),
                interruption: { [weak self] isWriting in
                    self.map { $0.interruption(of: job, isWriting: isWriting) } ?? Failure(.scope, "这个任务已经结束。")
                },
                count: { [weak self] in self?.tally($0) })
            let result: Result<Reply, Failure>
            do {
                let reply = try runner.run(job)
                if case .values = job { try runner.checkDelivery() }
                if case .login(let login) = job, login.delivery == nil { try runner.checkDelivery() }
                result = .success(reply)
            } catch {
                var failure = error as? Failure ?? Failure(.unavailable, "任务进程出错。", cause: .failed)
                if failure.cause == nil {
                    if record.scope.allowsOTP {
                        failure.cause = .failed
                    } else if !record.isSingleUse, case .login = job {
                        // A directory count (including zero) is a successful reply.
                        // A failed in-flight login must never leave a reusable grant.
                        failure.cause = .failed
                    }
                }
                result = .failure(failure)
            }
            if case .failure(let failure) = result, let cause = failure.cause {
                halt(cause, step: job.action, message: failure.message, job: job)
            }
            _ = try? store.update(record.id) { record in
                var outcome = "完成"
                if case .failure(let failure) = result { outcome = failure.message }
                record.steps.append(StepNote(at: Date(), action: job.action, target: job.target, outcome: outcome))
                record.steps = record.steps.suffix(50)
            }
            locked {
                running = nil
                lastUse = Date()
                if let key = job.mergeKey, flights[key] === flight { flights[key] = nil }
                flight.result = result
            }
        }
    }
}
