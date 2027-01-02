import CryptoKit
import Darwin
import Foundation

/// The only non-secret metadata passed to the standalone, hash-pinned client.
struct SSHEndpoint: Codable, Equatable {
    let alias, address, user, server, client: String
    let port: Int
}

public struct SSHStatus: Codable, Equatable {
    let target: SSHEndpoint
    let vault, vaultID, service, item, operation: String
    static var helper: String {
        URL(fileURLWithPath: Toolset.executablePath()).deletingLastPathComponent()
            .appendingPathComponent("1passagent-ssh").path
    }
    var binding: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(self) else { return Data() }
        return Data(SHA256.hash(data: bytes))
    }
    var denied: Failure { Failure(.scope, "SSH 身份、目标、用途或服务账户绑定不符，已停止。", cause: .failed) }
    static func isAlias(_ s: String) -> Bool {
        (1...39).contains(s.utf8.count) && !s.hasPrefix("-")
            && s.utf8.allSatisfy {
                (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
    }
    static func checkKey(_ encoded: String) -> Bool {
        guard let b = Data(base64Encoded: encoded), b.count == 51 else { return false }
        return b.starts(with: [0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32])
    }
    func check(_ settings: Settings) throws {
        var ip = in_addr()
        guard Self.isAlias(target.alias), operation == "status",
            ["AI", "Work"].contains(vault), TextRules.isID(vaultID), TextRules.isID(item),
            settings.vaultIDs?[vault] == vaultID, settings.resolve(vault) == vaultID,
            settings.allowedVaults?.contains(where: { settings.resolve($0) == vaultID }) == true,
            !settings.isProtected(vault), !settings.isProtected(vaultID),
            settings.serviceAccounts.filter({
                $0.name == service && $0.opWhyKeychain != true && $0.vaults.contains(vaultID)
            }).count == 1,
            !target.address.contains("\0"), inet_pton(AF_INET, target.address, &ip) == 1,
            (1...65535).contains(target.port),
            target.user.range(of: #"\A[a-z_][a-z0-9_-]{0,30}\z"#, options: .regularExpression) != nil,
            Self.checkKey(target.server), Self.checkKey(target.client), target.server != target.client
        else { throw denied }
    }
    static func checkHelper() throws {
        #if ONEPASSAGENT_SSH
            let p = helper
            let identity = try ProgramIdentity(path: p)
            guard identity.resolvedPath == p, let bytes = try? Data(contentsOf: URL(fileURLWithPath: p)),
                SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == SSHBuild.digest
            else { throw Failure(.scope, "SSH 接收程序与构建记录不一致。", cause: .failed) }
            try identity.verify(path: p)
        #else
            throw Failure(.scope, "当前构建没有 SSH 客户端，请使用 scripts/build-ssh.sh 构建。")
        #endif
    }
    public static func load(alias: String, home: String) throws -> SSHStatus {
        #if !ONEPASSAGENT_SSH
            try checkHelper()
        #endif
        guard isAlias(alias) else { throw Failure(.usage, "SSH 主机别名无效。") }
        let store = try TaskStore(home: home)
        let folder = store.root.appendingPathComponent("ssh")
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == getuid(), info.st_mode & 0o777 == 0o700,
            let data = try TaskStore.readPrivateFile(folder.appendingPathComponent(alias + ".json").path),
            data.count <= 4096, let p = try? JSONDecoder().decode(Self.self, from: data),
            p.target.alias == alias
        else { throw Failure(.scope, "该主机尚未登记只读 SSH 授权或登记文件不可用。没有访问 1Password。") }
        try p.check(Settings.load(store.settings))
        try checkHelper()
        return p
    }
    public func plan() throws -> (ValuesJob, Scope) {
        let ref = try SecretReference(parts: [vault, item, "credential"])
        var job = ValuesJob(references: [ref], program: Self.helper)
        job.ssh = self
        var scope = Scope(vaults: [vault], programs: [Self.helper], unattended: true)
        scope.sshBinding = binding
        return (job, scope)
    }
    func accepts(_ job: ValuesJob, _ scope: Scope) throws {
        let (expected, permit) = try plan()
        guard !binding.isEmpty, job.ssh == self, job.program == expected.program,
            job.references == expected.references, scope == permit
        else { throw denied }
    }
    func verifyLive(home: String) throws {
        guard try Self.load(alias: target.alias, home: home) == self else { throw denied }
    }
    func send(_ doc: ItemDocument, check: () throws -> Void) throws -> Reply {
        guard doc.category == "API_CREDENTIAL", doc.id == item,
            (doc.root["vault"] as? [String: Any])?["id"] as? String == vaultID,
            let fields = doc.root["fields"] as? [[String: Any]]
        else { throw denied }
        func unique(_ name: String, _ type: String) throws -> String {
            let found = fields.filter {
                $0["id"] as? String == name || ($0["label"] as? String)?.lowercased() == name
            }
            guard found.count == 1, let f = found.first, f["id"] as? String == name,
                f["type"] as? String == type, f["section"] == nil,
                let value = f["value"] as? String, !value.isEmpty, value.utf8.count <= 4096
            else { throw denied }
            return value
        }
        guard try unique("username", "STRING") == target.user,
            try unique("hostname", "STRING") == target.alias
        else { throw denied }
        struct Message: Encodable {
            let target: SSHEndpoint
            let operation, key: String
        }
        var input = try JSONEncoder().encode(
            Message(target: target, operation: operation, key: unique("credential", "CONCEALED")))
        defer { input.resetBytes(in: 0..<input.count) }
        let launch = Launch(
            path: Self.helper, arguments: [],
            environment: ["ONEPASSAGENT_UNATTENDED": "1", "PATH": "/usr/bin:/bin"])
        try check()
        var interrupted: Error?
        var nextCheck = Date()
        let reply = try capture(launch, input: input, limit: 18) {
            guard Date() >= nextCheck else { return false }
            nextCheck = Date().addingTimeInterval(0.35)
            do {
                try check()
                return false
            } catch {
                interrupted = error
                return true
            }
        }
        if let interrupted { throw interrupted }
        try check()
        func failure(_ msg: String) -> Failure { Failure(.unavailable, msg, cause: .failed) }
        switch reply.end {
        case .exited(0): break
        case .exited(11): throw failure("专用密钥格式或客户端公钥不符，未发起连接。")
        case .exited(12): throw failure("无法连接已登记主机，未重试。")
        case .exited(13): throw failure("未通过 SSH 主机验证，未继续认证。")
        case .exited(14): throw failure("专用密钥未通过远端认证，没有换用其他身份。")
        case .exited(15): throw failure("远端只读状态请求失败或结果不符，未重试。")
        case .timedOut: throw failure("只读 SSH 检查超时，已停止。")
        default: throw failure("只读 SSH 检查已停止。")
        }
        let parts = String(decoding: reply.output, as: UTF8.self).split(whereSeparator: {
            $0.isWhitespace
        })
        guard !reply.outputTruncated, reply.output.count < 120, parts.count == 5,
            parts[0] == "1PA-STATUS-1", parts[1] == "Darwin",
            let up = UInt64(parts[2]), let total = UInt64(parts[3]), let free = UInt64(parts[4]),
            total > 0, free <= total, up < 3_155_760_000
        else { throw failure("无法核实远程状态。") }
        return .sshStatus(uptimeSeconds: up, totalKiB: total, freeKiB: free)
    }
}
