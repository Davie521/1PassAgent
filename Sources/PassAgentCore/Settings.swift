import Darwin
import Foundation
import OpSignature

/// ~/.1passagent/config.json. It names service accounts and their vaults. Tokens stay in the keychain.
public struct Settings: Codable, Equatable {
    public struct ServiceAccount: Codable, Equatable {
        public var name: String
        public var vaults: [String]
    }

    public var serviceAccounts: [ServiceAccount] = []

    private enum CodingKeys: String, CodingKey { case serviceAccounts = "service_accounts" }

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
        let service = serviceAccounts.first { $0.vaults.contains { TextRules.isSame($0, vault) } }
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
        var clean = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "OP_INJECT_NO_WARNING": "true"]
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
