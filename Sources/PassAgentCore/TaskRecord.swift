import CryptoKit
import Foundation

/// What the user allowed for one task. Reading never implies writing.
public struct Scope: Codable, Equatable {
    public var account: String?
    public var vaults: [String]
    public var sites: [WebOrigin]
    public var programs: [String]
    public var mayWrite: Bool
    /// Only service accounts may answer. The personal account is never asked.
    public var unattended: Bool

    public init(
        account: String? = nil, vaults: [String] = [], sites: [WebOrigin] = [], programs: [String] = [],
        mayWrite: Bool = false, unattended: Bool = false
    ) {
        self.account = account
        self.vaults = vaults
        self.sites = sites
        self.programs = programs
        self.mayWrite = mayWrite
        self.unattended = unattended
    }

    func check(_ job: Job) throws {
        func outside(_ what: String) -> Failure {
            Failure(.scope, "\(what)不在这个任务的许可范围内。需要用户同意后另建任务。")
        }
        for vault in job.vaults where !vaults.contains(where: { TextRules.isSame($0, vault) }) { throw outside("保险库“\(vault)”") }
        switch job {
        case .values(let job):
            guard programs.contains(job.program) else { throw outside("程序 \(job.program)") }
        case .login(let job):
            guard sites.contains(job.site) else { throw outside("网站 \(job.site)") }
        case .create, .edit:
            guard mayWrite else { throw outside("写入 1Password") }
            guard !unattended else { throw Failure(.scope, "无人值守任务只能读取，不能写入。") }
        }
    }
}

/// Demand, CLI calls and prompts are three different numbers and are never mixed.
public struct Tally: Codable, Equatable {
    public var fieldsAsked = 0
    /// Fields served by another field of the same read.
    public var fieldsMerged = 0
    /// Requests that joined a read already under way.
    public var requestsMerged = 0
    public var reads = 0
    /// Calls that list items without any field value.
    public var lookups = 0
    public var writes = 0
    public var promptsSeen = 0
    /// Windows appeared but could not be attributed to this task.
    public var promptsUnclear = 0

    public init() {}
}

public struct StopNote: Codable, Equatable {
    public let id: String
    public let at: Date
    public let cause: StopCause
    public let step: String
    public let message: String
}

public struct StepNote: Codable, Equatable {
    public let at: Date
    public let action: String
    public let target: String
    public let outcome: String
}

public struct TaskRecord: Codable {
    public enum State: String, Codable { case active, ended, stopped }

    public let id: String
    public let reason: String
    public let conversation: String?
    public let createdAt: Date
    public let expiresAt: Date
    public let scope: Scope
    /// Made for a single command. Its broker leaves with that command.
    public let isSingleUse: Bool
    /// Stops the user has explicitly agreed to try again after.
    public let approvedRetries: [String]
    public var state = State.active
    public var stop: StopNote?
    public var tally = Tally()
    public var steps: [StepNote] = []

    public var isExpired: Bool { Date() >= expiresAt }

    func requireUsable(by conversation: String?) throws {
        switch state {
        case .stopped: throw Self.stopped(stop)
        case .ended: throw Failure(.scope, "这个任务已经结束。新的事情请新建任务。")
        case .active: break
        }
        guard !isExpired else { throw Failure(.scope, "这个任务已过有效期。请和用户确认后新建任务。") }
        guard self.conversation == conversation else {
            throw Failure(.scope, "这个任务属于另一个对话，不能在这里使用。")
        }
    }

    static func stopped(_ note: StopNote?) -> Failure {
        guard let note else { return Failure(.stopped, "任务已停止。不要重试。") }
        return Failure(.stopped, "任务已停止（\(note.cause.label)）：\(note.message)" + advice(note))
    }

    /// What the agent should do next. Only a failed lookup may be corrected without asking the user.
    static func advice(_ note: StopNote) -> String {
        note.cause.needsUser
            ? "不要重试、换账号或另建任务。用户明确同意后，新任务加上 --retry-approved \(note.id)。"
            : "这个任务已停止。更正后可以新建任务；原样重试要先得到用户同意，并加上 --retry-approved \(note.id)。"
    }
}

/// Identifies the chat a command came from, so tasks are not shared by accident.
public enum Conversation {
    private static let variables = ["CODEX_THREAD_ID", "CLAUDE_CODE_SESSION_ID", "TERM_SESSION_ID"]

    public static func identify(_ environment: Environment) -> String? {
        for name in variables {
            if let value = environment[name], !value.isEmpty { return digest("\(name)=\(value)") }
        }
        return nil
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
