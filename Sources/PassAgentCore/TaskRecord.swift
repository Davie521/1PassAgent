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
    var sshBinding: Data?
    public var discoverPersonal: Bool?
    public var auditOnly: Bool?
    public var linkIndex: Bool?
    // Optional to keep existing task records readable. Do not persist the login name.
    private var otpBinding: String?
    private var websiteBinding: String?
    public var isWebsiteLogin: Bool { websiteBinding != nil }
    public var allowsOTP: Bool { otpBinding != nil || isWebsiteLogin }

    public init(website: WebsiteLogin) throws {
        try website.validate()
        self.init(vaults: [website.vault], sites: [website.site], unattended: true)
        websiteBinding = website.binding
    }

    public mutating func enableOTP(item: String, username: String) throws {
        try TextRules.name(item, "条目")
        try TextRules.name(username, "目标账号")
        guard vaults.count == 1, sites.count == 1, programs.isEmpty, !mayWrite,
              sites[0].scheme == "https", discoverPersonal != true else {
            throw Failure(.scope, "动态验证码任务限一个库、一个 HTTPS 网站，只允许登录，不允许写入或运行程序。")
        }
        otpBinding = Conversation.digest(item + "\n" + username)
    }

    public init(
        account: String? = nil, vaults: [String] = [], sites: [WebOrigin] = [], programs: [String] = [],
        mayWrite: Bool = false, unattended: Bool = false, discoverPersonal: Bool = false
    ) {
        self.account = account
        self.vaults = vaults
        self.sites = sites
        self.programs = programs
        self.mayWrite = mayWrite
        self.unattended = unattended
        self.discoverPersonal = discoverPersonal ? true : nil
    }

    func check(_ job: Job) throws {
        func outside(_ what: String) -> Failure {
            Failure(.scope, "\(what)不在这个任务的许可范围内。需要用户同意后另建任务。")
        }
        if sshBinding != nil {
            guard case .values(let request) = job, let ssh = request.ssh else { throw outside("只读 SSH") }
            try ssh.accepts(request, self)
            return
        } else if case .values(let request) = job, request.ssh != nil { throw outside("只读 SSH") }
        if let websiteBinding {
            guard case .website(let request) = job, request.binding == websiteBinding, unattended, !mayWrite,
                  account == nil, otpBinding == nil, programs.isEmpty, sites == [request.site], vaults == [request.vault]
            else { throw outside("自动登录") }
            return
        }
        if let otpBinding {
            guard case .login(let login) = job, let request = login.delivery,
                  !request.submitLogin, request.form == .login, request.site == login.site, request.page == login.page,
                  request.profile?.isEmpty == false, !login.automatic, !login.discoverPersonal,
                  request.accountText == nil || request.accountText == login.expectedUsername,
                  request.expectedUsername == nil || request.expectedUsername == login.expectedUsername,
                  !login.lookupOnly, login.additionalVaults.isEmpty, let username = login.expectedUsername,
                  Conversation.digest(login.item + "\n" + username) == otpBinding,
                  [[LoginField.username], [.password], [.username, .password], [.otp]].contains(login.fields),
                  request.slots == login.fields.map(\.rawValue) else {
                throw outside("动态验证码任务的登录条目、账号或页面")
            }
        } else if case .login(let login) = job, login.delivery != nil || login.fields.contains(.otp) {
            throw outside("动态验证码")
        }
        if auditOnly == true {
            guard case .audit = job else { throw outside("非目录操作") }
        }
        if discoverPersonal == true {
            guard case .login(let login) = job, login.discoverPersonal, login.automatic,
                  !unattended, !mayWrite else { throw outside("自动定位个人库") }
        }
        for vault in job.vaults where !vaults.contains(where: { TextRules.isSame($0, vault) }) { throw outside("保险库“\(vault)”") }
        switch job {
        case .website: throw outside("自动提交")
        case .audit:
            guard auditOnly == true, !mayWrite else { throw outside("目录盘点") }
        case .vaultInfo:
            guard unattended, !mayWrite, account == nil else { throw outside("服务账户库名查询") }
        case .values(let job):
            guard programs.contains(job.program) else { throw outside("程序 \(job.program)") }
        case .login(let job):
            guard job.discoverPersonal == (discoverPersonal == true) else { throw outside("保险库目录查询") }
            guard sites.contains(job.site) else { throw outside("网站 \(job.site)") }
            if job.frameBinding != nil {
                guard !allowsOTP, !mayWrite, programs.isEmpty, sites == job.browserSites else {
                    throw outside("外层网页和登录框")
                }
            }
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
    public var biometricRequests: Int?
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
    // Optional for compatibility with records written before collaborative tasks.
    var agents: Set<String>?
    public var agentCount: Int { agents?.count ?? 0 }
    var participants: Set<String> { (agents ?? []).union([conversation].compactMap { $0 }) }

    public func includes(_ caller: String?) -> Bool {
        conversation == caller || (caller.map { agents?.contains($0) == true } ?? false)
    }

    public let createdAt: Date
    public let expiresAt: Date
    public let scope: Scope
    /// Made for a single command. Its broker leaves with that command.
    public let isSingleUse: Bool
    /// Stops the user has explicitly agreed to try again after.
    public let approvedRetries: [String]
    public var state = State.active
    public var stop: StopNote?
    var otpStarted: Bool?
    /// A reusable native session is limited to its first authorized item.
    /// Never persist a protected item's name, username or secret.
    var protectedItem: ItemKey?
    var protectedIdentity: ItemKey?
    // Optional so old tasks remain inspectable and stoppable. Never silently rebind them.
    private(set) var settingsDigest: Data?
    private(set) var recipients: [String: ProgramIdentity]?

    private struct Policy: Encodable {
        // A task opened under an earlier approval policy must start again.
        let authorizationPolicy = "native-vault-v3"
        let settings: Settings
        let opConfig, xdgConfig: String?
    }

    mutating func bindPolicy(_ settings: Settings, environment: Environment) throws {
        settingsDigest = try Self.digest(settings, environment)
        if !scope.programs.isEmpty {
            var pins: [String: ProgramIdentity] = [:]
            for path in Set(scope.programs) { pins[path] = try ProgramIdentity(path: path) }
            recipients = pins
        }
    }

    static func digest(_ settings: Settings, _ environment: Environment) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let policy = Policy(settings: settings, opConfig: environment["OP_CONFIG_DIR"], xdgConfig: environment["XDG_CONFIG_HOME"])
        return Data(SHA256.hash(data: try encoder.encode(policy)))
    }

    func checkPolicy(_ digest: Data, job: Job) throws {
        try checkDigest(digest)
        try checkTarget(job)
    }

    func checkDigest(_ digest: Data) throws {
        guard settingsDigest == digest else {
            throw Failure(.scope, "任务未绑定当前配置或配置已经变化，已拒绝访问。请重新确认授权范围。", cause: .failed)
        }
    }

    func checkTarget(_ job: Job) throws {
        if let protectedItem, job.itemKeys != [protectedItem] {
            throw Failure(.scope, "该任务已绑定另一条受保护记录，不能复用其授权。")
        }
        if case .values(let request) = job {
            try recipient(for: request.program).verify(path: request.program)
        }
    }

    func recipient(for path: String) throws -> ProgramIdentity {
        guard let pinned = recipients?[path] else { throw Failure(.scope, "此任务未绑定接收程序。") }
        return pinned
    }

    public var tally = Tally()
    public var steps: [StepNote] = []

    public var isExpired: Bool { Date() >= expiresAt }

    public func requireUsable(by conversation: String?) throws {
        switch state {
        case .stopped: throw Self.stopped(stop)
        case .ended: throw Failure(.scope, "这个任务已经结束。新的事情请新建任务。")
        case .active: break
        }
        guard !isExpired else { throw Failure(.scope, "这个任务已过有效期。请和用户确认后新建任务。") }
        guard includes(conversation) else {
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
