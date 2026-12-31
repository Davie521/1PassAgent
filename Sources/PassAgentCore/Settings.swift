import Darwin
import Foundation
import OpSignature

/// ~/.1passagent/config.json. It names service accounts and their vaults. Tokens stay in the keychain.
public struct Settings: Codable, Equatable {
    public struct ServiceAccount: Codable, Equatable {
        public var name: String
        public var vaults: [String]
        public var opWhyKeychain: Bool?
    }

    public var serviceAccounts: [ServiceAccount] = []

    public var loginVaults: [String]?
    public var otpVaults: [String]?
    public var automaticLoginVault: String?

    /// Opt-in for the separate login command only. Never infer it from a readable vault.
    public func loginVault() throws -> String {
        guard let name = automaticLoginVault, TextRules.isSame(name, "AI"),
              TextRules.isID(resolve(name)), let allowedVaults, let loginVaults, let otpVaults,
              [allowedVaults, loginVaults, otpVaults].allSatisfy({ list in
                  list.contains { resolve($0) == resolve(name) }
              }),
              serviceAccounts.contains(where: { $0.opWhyKeychain != true && $0.vaults.contains(resolve(name)) }) else {
            throw Failure(.scope, "未启用指定 AI 库的自动提交、验证码或原生服务身份。未访问条目。")
        }
        return name
    }
    public var allowedVaults: [String]?
    public var protectedVaults: [String]?
    public var vaultIDs: [String: String]?

    func resolve(_ name: String) -> String {
        vaultIDs?.first { TextRules.isSame($0.key, name) }?.value ?? name
    }

    func isProtected(_ vault: String) -> Bool {
        protectedVaults?.contains { TextRules.isSame(resolve($0), resolve(vault)) } == true
    }

    /// Use the configured search order, preserving the spelling authorized by
    /// the task. Two aliases for one pinned ID must not produce two lookups.
    public func loginSearch(in scope: Scope) throws -> [String] {
        if scope.vaults.count == 1 { return scope.vaults }
        guard scope.unattended, let loginVaults else {
            throw Failure(.scope, "多库自动查找需要免交互任务和已配置的登录库。")
        }
        let names = loginVaults.compactMap { configured in
            scope.vaults.first { TextRules.isSame(resolve($0), resolve(configured)) }
        }
        guard !names.isEmpty else {
            throw Failure(.scope, "任务范围与已配置的登录库没有交集。")
        }
        return names
    }

    func usesProtectedVault(_ job: Job) -> Bool {
        job.vaults.contains(where: isProtected)
    }

    /// Opting into the vault split makes an ordinary read service-only.
    /// An allowlist alone is not a service-account binding.
    func missingReadBinding(_ vault: String) -> Bool {
        guard protectedVaults?.isEmpty == false, !isProtected(vault) else { return false }
        let resolved = resolve(vault)
        return !serviceAccounts.contains { service in
            service.vaults.contains { TextRules.isSame($0, resolved) }
        }
    }

    func checkAccess(_ job: Job, in scope: Scope, shared: Bool = false) throws {
        if case .login(let login) = job, login.frameBinding != nil {
            guard !shared else { throw Failure(.scope, "嵌入登录仅允许单人任务。") }
        }
        if case .website(let request) = job {
            guard try loginVault() == request.vault else { throw Failure(.scope, "自动登录库不匹配。") }
        }
        if usesProtectedVault(job) {
            let vaults = Set(job.vaults.map { resolve($0).lowercased() })
            guard !scope.unattended, !scope.allowsOTP, !shared, scope.vaults.count == 1, vaults.count == 1,
                  job.vaults.allSatisfy(isProtected) else {
                throw Failure(.scope, "受保护库仅限单库、本人通过 1Password 授权的操作。")
            }
            switch job {
            case .create:
                return
            // Match the exact grouping used by typed reads. Case-folding here
            // could authorize two different lookups in one protected request.
            case .values(let request) where Set(request.references.map { [$0.vault, $0.item] }).count == 1:
                return
            case .login(let request) where !request.automatic && !request.lookupOnly &&
                !request.discoverPersonal && request.additionalVaults.isEmpty && request.delivery == nil && !request.fields.contains(.otp):
                return
            default:
                throw Failure(.scope, "受保护库只允许新增或经 1Password 原生验证读取指定条目。")
            }
        }
        if case .login(let request) = job, request.discoverPersonal {
            throw Failure(.scope, "自动查找必须限定在明确授权的登录库。")
        }
        guard let allowed = allowedVaults else { return }
        let approved = Set(allowed.map { resolve($0).lowercased() })
        guard job.vaults.allSatisfy({ approved.contains(resolve($0).lowercased()) }) else {
            throw Failure(.scope, "保险库不在本机授权范围内，没有访问 1Password。")
        }
        switch job {
        case .create, .edit: break // Writes already require an authorized personal identity.
        default:
            if job.vaults.contains(where: missingReadBinding) {
                throw Failure(.scope, "普通库尚未绑定只读服务账户，无法免交互读取。")
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case otpVaults = "otp_vaults", automaticLoginVault = "automatic_login_vault"
        case serviceAccounts = "service_accounts", loginVaults = "login_vaults"
        case allowedVaults = "allowed_vaults", vaultIDs = "vault_ids", protectedVaults = "protected_vaults"
    }

    public init(serviceAccounts: [ServiceAccount] = []) { self.serviceAccounts = serviceAccounts }

    public static func load(_ url: URL) throws -> Settings {
        guard let data = try TaskStore.readPrivateFile(url.path) else { return Settings() }
        guard let settings = try? JSONDecoder().decode(Settings.self, from: data) else {
            throw Failure(.usage, "\(url.path) 格式有误。")
        }
        let vaults = settings.serviceAccounts.flatMap(\.vaults).map { $0.lowercased() }
        guard Set(vaults).count == vaults.count else {
            throw Failure(.usage, "同一个保险库只能分配给一个服务账户，请检查 \(url.path)。")
        }
        if let mappings = settings.vaultIDs {
            guard Set(mappings.keys.map { $0.lowercased() }).count == mappings.count,
                  Set(mappings.values).count == mappings.count else {
                throw Failure(.scope, "保险库映射重复。")
            }
            for (name, id) in mappings {
                try TextRules.name(name, "库名")
                guard !TextRules.isID(name), !vaults.contains(name.lowercased()),
                      TextRules.isID(id), vaults.contains(id) else {
                    throw Failure(.scope, "库名只能绑定已配置的服务账户保险库编号。")
                }
            }
        }
        if let allowed = settings.allowedVaults {
            for name in allowed { try TextRules.name(name, "授权库") }
        }
        if let protected = settings.protectedVaults {
            guard let allowed = settings.allowedVaults else {
                throw Failure(.scope, "受保护库需要明确的普通库白名单。")
            }
            let ids = protected.map { settings.resolve($0).lowercased() }
            let unprotected = allowed + (settings.loginVaults ?? []) + (settings.otpVaults ?? [])
            let unattended = Set(unprotected.map { settings.resolve($0).lowercased() } + vaults)
            guard Set(ids).count == ids.count, ids.allSatisfy({ !unattended.contains($0) }),
                  protected.allSatisfy({ !TextRules.isID($0) }) else {
                throw Failure(.scope, "受保护库不能重复、使用编号，或同时纳入普通库与服务账户。")
            }
            for name in protected { try TextRules.name(name, "受保护库") }
        }
        if let names = settings.otpVaults {
            let ids = names.map { settings.resolve($0).lowercased() }
            let allowed = settings.allowedVaults?.map { settings.resolve($0).lowercased() } ?? vaults
            let native = settings.serviceAccounts.filter { $0.opWhyKeychain != true }.flatMap(\.vaults).map { $0.lowercased() }
            guard Set(ids).count == ids.count, ids.allSatisfy({ native.contains($0) && allowed.contains($0) }) else {
                throw Failure(.scope, "动态验证码库需要绑定原生服务账户组件且在本机授权范围内。")
            }
            for name in names { try TextRules.name(name, "动态验证码库") }
        }
        if let names = settings.loginVaults {
            let resolved = names.map { settings.resolve($0).lowercased() }
            let allowed = settings.allowedVaults?.map { settings.resolve($0).lowercased() } ?? vaults
            guard !names.isEmpty, Set(resolved).count == names.count,
                  resolved.allSatisfy({ vaults.contains($0) && allowed.contains($0) }) else {
                throw Failure(.scope, "自动登录库必须明确绑定服务账户且不能重复。")
            }
            for name in names { try TextRules.name(name, "自动登录库") }
        }
        guard Set(settings.serviceAccounts.map(\.name)).count == settings.serviceAccounts.count else {
            throw Failure(.usage, "服务账户名称重复。")
        }
        for account in settings.serviceAccounts {
            guard !account.name.isEmpty, account.name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                throw Failure(.usage, "服务账户名称只能用英文字母、数字和短横线。")
            }
        }
        return settings
    }

    /// Chosen before the first call, by vault name or id. A failed service account never falls back to the
    /// personal one, and neither does a different spelling of the same name.
    func identity(for vault: String, in scope: Scope) throws -> Identity {
        let service = serviceAccounts.first { $0.vaults.contains { TextRules.isSame($0, resolve(vault)) } }
        if (service?.opWhyKeychain == true || (service != nil && (scope.allowsOTP || allowedVaults != nil))) && scope.account != nil {
            throw Failure(.scope, "已有服务账户的库不允许切换到个人账户。")
        }
        if scope.unattended {
            guard scope.account == nil else { throw Failure(.usage, "无人值守任务不能指定个人账户。") }
            guard let service else {
                throw Failure(.scope, "保险库“\(vault)”没有对应的服务账户。无人值守任务已停止，没有访问个人账户。")
            }
            return .service(service.name)
        }
        if let account = scope.account { return .personal(account: account) }
        if service == nil, !serviceAccounts.isEmpty, TextRules.isID(vault) {
            throw Failure(.usage, "保险库写的是编号，无法判断是否归服务账户读取。请改用名称，或把这个编号加进服务账户配置。")
        }
        return service.map { .service($0.name) } ?? .personal(account: nil)
    }
}

/// The programs this tool starts and where it finds them.
public struct Toolset {
    public var op: String?
    public var card: String
    public var keychain: String
    public var browserPort: UInt16 = 19825
    var checksSignature = true
    /// Time for the user to reach the fingerprint sensor.
    var personalLimit: TimeInterval = 120
    var serviceLimit: TimeInterval = 30
    /// Matches how long 1Password keeps an unused authorization.
    var idleLimit: TimeInterval = 600
    /// A broker for one command goes away if that command never arrives.
    var arrivalLimit: TimeInterval = 10

    public static func installed(environment: Environment) -> Toolset {
        let here = URL(fileURLWithPath: executablePath()).deletingLastPathComponent()
        // Upgrades leave the keychain helper alone, because macOS ties keychain access to that exact binary.
        let shared = here.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("keychain/1passagent-keychain").path
        let sibling = here.appendingPathComponent("1passagent-keychain").path
        var tools = Toolset(
            op: OpSignature.installed(),
            card: here.appendingPathComponent("1passagent-card").path,
            keychain: FileManager.default.isExecutableFile(atPath: shared) ? shared : sibling)
        #if DEBUG
        // Test doubles exist only in debug builds. A release build ignores these variables.
        if let path = environment["ONEPASSAGENT_TEST_OP"] {
            tools.op = path
            tools.checksSignature = false
        }
        if let path = environment["ONEPASSAGENT_TEST_CARD"] { tools.card = path }
        if let path = environment["ONEPASSAGENT_TEST_KEYCHAIN"] { tools.keychain = path }
        if let port = environment["ONEPASSAGENT_TEST_PORT"].flatMap(UInt16.init) { tools.browserPort = port }
        if let limit = environment["ONEPASSAGENT_TEST_CALL_LIMIT"].flatMap(TimeInterval.init) { tools.personalLimit = limit }
        if let limit = environment["ONEPASSAGENT_TEST_ARRIVAL_LIMIT"].flatMap(TimeInterval.init) { tools.arrivalLimit = limit }
        if let limit = environment["ONEPASSAGENT_TEST_IDLE_LIMIT"].flatMap(TimeInterval.init) { tools.idleLimit = limit }
        #endif
        return tools
    }

    func genuineOp() throws -> String {
        guard let op else {
            throw Failure(.unavailable, "没有找到 1Password CLI。请安装到 /opt/homebrew/bin 或 /usr/local/bin。")
        }
        guard !checksSignature || OpSignature.isGenuine(op) else {
            throw Failure(.unavailable, "\(op) 不是 1Password 官方签名的程序，已拒绝运行。")
        }
        return op
    }

    /// The real location of this program, with links resolved.
    public static func executablePath() -> String {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0, let real = realpath(buffer, nil) else {
            return CommandLine.arguments[0]
        }
        defer { free(real) }
        return String(cString: real)
    }

    /// Nothing from the caller reaches the CLI by accident, least of all another account's session or token.
    static func cleanEnvironment(_ environment: Environment) -> Environment {
        var clean = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
                     "OP_INJECT_NO_WARNING": "true", "OP_CACHE": "false"]
        for name in ["HOME", "TMPDIR", "XDG_CONFIG_HOME", "OP_CONFIG_DIR"] { clean[name] = environment[name] }
        #if DEBUG
        for (name, value) in environment where name.hasPrefix("ONEPASSAGENT_TEST_") { clean[name] = value }
        #endif
        return clean
    }
}

public func homeDirectory(_ environment: Environment) throws -> String {
    if let home = environment["HOME"], home.hasPrefix("/") { return home }
    guard let entry = getpwuid(getuid()), let home = entry.pointee.pw_dir else {
        throw Failure(.unavailable, "无法确定主目录。")
    }
    return String(cString: home)
}
