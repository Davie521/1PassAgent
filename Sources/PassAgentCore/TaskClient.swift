import Darwin
import Foundation

/// A command's side of one task.
public final class TaskClient {
    public let store: TaskStore
    public let record: TaskRecord
    private let environment: Environment
    private var broker: pid_t?

    public init(store: TaskStore, record: TaskRecord, environment: Environment) {
        self.store = store
        self.record = record
        self.environment = environment
    }

    public func perform(_ job: Job, reason: String?, project: String) throws -> Reply {
        // Checked before a broker starts, so a refused request costs nothing. The broker checks again.
        try job.checkNames()
        let current = try store.load(record.id)
        let conversation = Conversation.identify(environment)
        try current.requireUsable(by: conversation)
        try current.scope.check(job)
        try store.checkEarlierStops(current, job)

        let connection = try connect(startsBroker: true)!
        let envelope = Envelope(task: record.id, conversation: conversation, job: job, reason: reason, project: project)
        try Frame.send(JSONEncoder().encode(envelope), to: connection.raw)
        guard let data = Frame.receive(from: connection.raw, within: 900),
              let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            try store.load(record.id).requireUsable(by: conversation)
            throw Failure(.uncertain, "任务进程意外退出，结果未知。请先核实，不要直接重做。")
        }
        if case .failed(let failure) = reply { throw failure }
        return reply
    }

    /// The hello message proves that a broker accepted this connection, so starting another one after a
    /// missed hello can never run a request twice.
    private func connect(startsBroker: Bool) throws -> Descriptor? {
        let path = store.socketPath(record.id)
        for _ in 0..<3 {
            let connection = try store.withLock(store.lockName(record.id)) { () -> Descriptor? in
                if let open = try LocalSocket.connect(to: path) { return open }
                guard startsBroker else { return nil }
                unlink(path)
                try start()
                return try LocalSocket.connect(to: path)
            }
            guard let connection else {
                if startsBroker { continue }
                return nil
            }
            if Frame.receive(from: connection.raw, within: 5) == Broker.hello { return connection }
        }
        throw Failure(.unavailable, "任务进程没有响应。")
    }

    private func start() throws {
        let ready = try Descriptor.pipe(), null = try Descriptor.null()
        broker = try spawn(Launch(
            path: Toolset.executablePath(), arguments: ["__broker", record.id],
            environment: Toolset.cleanEnvironment(environment),
            descriptors: [0: null.raw, 1: null.raw, 2: null.raw, 3: ready.write.raw], newSession: true))
        ready.write.close()
        var wait = pollfd(fd: ready.read.raw, events: Int16(POLLIN), revents: 0)
        var byte: UInt8 = 0
        guard poll(&wait, 1, 5000) == 1, read(ready.read.raw, &byte, 1) == 1 else {
            throw Failure(.unavailable, "任务进程无法启动。请运行 1passagent doctor 检查。")
        }
    }

    private func tell(_ control: Control) {
        guard let connection = try? connect(startsBroker: false),
              let data = try? JSONEncoder().encode(Envelope(task: record.id, control: control)) else { return }
        try? Frame.send(data, to: connection.raw)
        _ = Frame.receive(from: connection.raw, within: 5)
    }

    /// Finished normally. The permission ends here.
    public func end() throws {
        try store.update(record.id) { if $0.state == .active { $0.state = .ended } }
        tell(.end)
        if let broker { _ = reap(broker) }
    }

    /// The user said stop.
    @discardableResult
    public func stop() throws -> StopNote {
        tell(.stop)
        return try store.stop(record.id, .cancelled, step: "等待中", message: "用户要求停止。")
    }

    public func note(_ action: String, target: String, outcome: String) {
        _ = try? store.update(record.id) {
            $0.steps.append(StepNote(at: Date(), action: action, target: target, outcome: outcome))
        }
    }
}
