import Foundation

/// An item as a hash, so that a refusal can be remembered without its name.
struct ItemKey: Codable, Hashable {
    private struct Part: Codable, Hashable {
        let digest: String, isID: Bool

        init(_ name: String) {
            digest = Conversation.digest(name.lowercased())
            isID = TextRules.isID(name)
        }

        /// A name and an id may mean the same thing. To be safe they count as the same.
        func mayBe(_ other: Part) -> Bool { isID != other.isID || digest == other.digest }
    }

    private let vault: Part, item: Part
    private var anyVault: Bool?
    private var anyItem: Bool?

    init(vault: String, item: String, anyVault: Bool = false, anyItem: Bool = false) {
        self.anyVault = anyVault ? true : nil
        self.anyItem = anyItem ? true : nil
        self.vault = Part(vault)
        self.item = Part(item)
    }

    func mayBe(_ other: ItemKey) -> Bool {
        (anyVault == true || other.anyVault == true || vault.mayBe(other.vault)) &&
        (anyItem == true || other.anyItem == true || item.mayBe(other.item))
    }
}

/// Everything a task can ask its broker to do with 1Password.
public enum Job: Codable {
    case audit([String])
    case vaultInfo([String])
    case values(ValuesJob)
    case login(LoginJob)
    case website(WebsiteLogin)
    case create(NewItem)
    case edit(ItemEdit)

    var vaults: [String] {
        switch self {
        case .audit(let ids), .vaultInfo(let ids): return ids
        case .values(let job): return job.references.map(\.vault)
        case .website(let job): return [job.vault]
        case .login(let job): return job.searchVaults
        case .create(let job): return [job.vault]
        case .edit(let job): return [job.vault]
        }
    }

    var fieldsAsked: Int {
        switch self {
        case .values(let job): return job.references.count
        case .login(let job): return job.lookupOnly ? 0 : job.fields.count
        case .create, .edit, .vaultInfo, .audit, .website: return 0
        }
    }

    /// Requests share a read only when fields, delivery target and page are the same. Task, identity and
    /// permission are the same by construction, because every task has its own broker. Writes never share.
    var mergeKey: String? {
        switch self {
        case .values(let job):
            if job.ssh != nil { return nil }
            return "values\n\(job.program)\n" + Set(job.references.map(\.description)).sorted().joined(separator: "\n")
        case .login:
            // Re-resolve every login, including simultaneous directory-only checks.
            return nil
        case .create, .edit, .vaultInfo, .audit, .website:
            return nil
        }
    }

    /// The items a job touches. A refusal covers them for the whole chat.
    var itemKeys: Set<ItemKey> {
        switch self {
        case .audit(let names): return Set(names.map { ItemKey(vault: $0, item: "", anyItem: true) })
        case .vaultInfo: return []
        case .website(let job): return [ItemKey(vault: job.vault, item: "", anyItem: true)]
        case .values(let job): return Set(job.references.map { ItemKey(vault: $0.vault, item: $0.item) })
        case .login(let job):
            return Set(job.searchVaults.map { ItemKey(vault: $0, item: job.item, anyVault: job.discoverPersonal, anyItem: job.automatic) })
        case .create(let item): return [ItemKey(vault: item.vault, item: item.title)]
        case .edit(let change): return [ItemKey(vault: change.vault, item: change.item)]
        }
    }

    /// A retry follows the logical login, not a particular tab, frame index or page load.
    /// Names are case-insensitive, but login usernames are compared exactly at delivery.
    var requestKey: String {
        guard case .login(let job) = self else { return legacyRequestKey }
        let vaults = Set(job.searchVaults.map { $0.lowercased().precomposedStringWithCanonicalMapping })
        let parts = [
            "login-v2",
            job.lookupOnly ? "lookup" : "fill",
            job.automatic ? "automatic" : "named",
            job.discoverPersonal ? "discover" : "scoped",
            job.delivery == nil ? "ordinary" : "bound",
            job.site.description,
            job.frameBinding?.receiver.description ?? "",
            job.automatic ? "" : job.item.lowercased().precomposedStringWithCanonicalMapping,
            job.expectedUsername?.precomposedStringWithCanonicalMapping ?? "",
            job.fields.map(\.rawValue).sorted().joined(separator: ",")
        ]
        // Names are validated as single lines. Only the digest goes into the stop record.
        return Conversation.digest((parts + vaults.sorted()).joined(separator: "\n"))
    }

    /// Retain the old digest for stops written before an upgrade or read after a rollback.
    var legacyRequestKey: String {
        var parts: [String]
        switch self {
        case .audit(let names): parts = ["audit"] + names.sorted()
        case .website(let job): parts = ["website", job.vault, job.site.description]
        case .vaultInfo(let ids): parts = ["vaultInfo"] + ids.sorted()
        case .values(let job):
            parts = ["values"] + Set(job.references.map(\.description)).sorted()
        case .login(let job):
            parts = [job.automatic ? "auto-\(job.site)" : "login", job.vault, job.item] + job.fields.map(\.rawValue).sorted()
        case .create(let item):
            parts = ["create", item.kind.rawValue, item.vault, item.title]
        case .edit(let change):
            parts = ["edit", change.vault, change.item, change.section ?? "", change.password?.rawValue ?? ""]
            parts += (change.texts + change.secrets).map(\.name)
            parts += [change.title.map { _ in "title" }, change.url.map { _ in "url" }, change.username.map { _ in "username" }].compactMap { $0 }
        }
        return Conversation.digest(parts.joined(separator: "\n").lowercased())
    }

    /// Every name that becomes an argument of the CLI. References have already checked theirs.
    public func checkNames() throws {
        switch self {
        case .audit(let names):
            guard !names.isEmpty, Set(names.map { $0.lowercased() }).count == names.count else {
                throw Failure(.usage, "用 --vault 明确指定要盘点的保险库。")
            }
            for name in names { try TextRules.name(name, "保险库") }
        case .vaultInfo(let ids):
            guard !ids.isEmpty, ids.allSatisfy(TextRules.isID), Set(ids).count == ids.count else {
                throw Failure(.usage, "请用 --vault 指定已授权的保险库编号，不要重复。")
            }
        case .website(let request): try request.validate()
        case .values(let job):
            // IPC decoding must enforce the same grammar as the CLI.
            guard !job.references.isEmpty else { throw Failure(.usage, "缺少字段引用。") }
            for ref in job.references {
                guard try SecretReference(ref.description) == ref else { throw Failure(.usage, "字段引用无效。") }
            }
        case .login(let job):
            guard job.form == .login || (!job.automatic && !job.lookupOnly &&
                job.delivery == nil && job.frameBinding == nil) else {
                throw Failure(.scope, "自动查找、嵌入登录和专用登录仅可用于登录表单。")
            }
            guard Set(job.fields).count == job.fields.count, !job.fields.isEmpty else {
                throw Failure(.usage, "登录字段为空或重复。")
            }
            if let frame = job.frameBinding {
                guard job.delivery == nil, !job.discoverPersonal, job.fields == [.username, .password],
                      job.page?.isEmpty == false, !frame.session.isEmpty, !frame.profile.isEmpty,
                      !frame.fingerprint.isEmpty else {
                    throw Failure(.scope, "嵌入登录必须绑定浏览器、会话、标签和账密表单。")
                }
                let target = try LoginFrameTarget(outer: job.site, receiver: frame.receiver)
                if !job.lookupOnly && job.automatic && !target.sameSite {
                    throw Failure(.scope, "跨站登录框需要明确指定已获准的条目。")
                }
            }
            for vault in job.searchVaults { try TextRules.name(vault, "保险库") }
            guard (job.additionalVaults.isEmpty && !job.lookupOnly) || (job.automatic && !job.discoverPersonal) else {
                throw Failure(.scope, "多库查询和仅查目录只允许在指定范围内自动匹配。")
            }
            try TextRules.name(job.item, "条目")
            if let expected = job.expectedUsername { try TextRules.name(expected, "目标账号") }
            guard !job.automatic || !job.fields.contains(.newPassword) else {
                throw Failure(.scope, "自动匹配不能读取待启用密码。")
            }
        case .create(let item):
            try TextRules.name(item.vault, "保险库")
            try TextRules.name(item.title, "条目")
        case .edit(let change):
            try TextRules.name(change.vault, "保险库")
            try TextRules.name(change.item, "条目")
            if let title = change.title { try TextRules.name(title, "条目") }
            if let section = change.section { try TextRules.fieldName(section, "分区") }
            for field in change.texts + change.secrets { try TextRules.fieldName(field.name, "字段") }
        }
    }

    var action: String {
        switch self {
        case .audit: return "仅盘点目录，分类风险"
        case .vaultInfo: return "核对保险库名称"
        case .website: return "匹配并提交登录（含验证码）"
        case .values: return "读取字段"
        case .login(let job):
            if job.fields == [.otp] { return "填写登录动态验证码" }
            if job.delivery != nil { return "登录（含第二因素许可）" }
            return job.lookupOnly ? "核对登录目录" : "读取登录信息"
        case .create: return "新建条目"
        case .edit(let job): return job.password?.label ?? "修改条目"
        }
    }

    var target: String {
        switch self {
        case .values(let job): return (job.program as NSString).lastPathComponent
        case .website(let job): return job.site.description
        case .login(let job):
            if let frame = job.frameBinding { return "\(job.site) → \(frame.receiver)" }
            return job.site.description
        case .create, .edit, .vaultInfo, .audit: return "1Password"
        }
    }

    /// Item names for the card. Long lists are shortened.
    var items: String {
        let names: [String]
        switch self {
        case .audit: names = ["不读取条目内容"]
        case .website: names = ["按来源唯一匹配"]
        case .vaultInfo: names = []
        case .values(let job): names = job.references.map(\.item)
        case .login(let job): names = [job.item]
        case .create(let job): names = [job.title]
        case .edit(let job): names = [job.item]
        }
        var seen = Set<String>()
        let unique = names.filter { seen.insert($0).inserted }
        return unique.prefix(2).joined(separator: "、") + (unique.count > 2 ? " 等 \(unique.count) 项" : "")
    }
}

public struct ValuesJob: Codable {
    var ssh: SSHStatus?
    /// One per variable, so the same field may appear more than once.
    public var references: [SecretReference]
    public var program: String

    public init(references: [SecretReference], program: String) {
        self.references = references
        self.program = program
    }
}

public struct LoginJob: Codable {
    public var form: LoginPage.Form = .login
    public var additionalVaults: [String] = []
    public var lookupOnly = false
    public var searchVaults: [String] { [vault] + additionalVaults }
    public var automatic = false
    public var discoverPersonal = false
    public var expectedUsername: String?
    public var vault: String
    public var item: String
    public var site: WebOrigin
    public var page: String?
    public var fields: [LoginField]
    public var delivery: LoginPage.Request?
    public var frameBinding: LoginFrameBinding?

    public var browserSites: [WebOrigin] {
        if let frameBinding { return [site, frameBinding.receiver] }
        return [site]
    }

    public init(vault: String, item: String, site: WebOrigin, page: String?, fields: [LoginField]) {
        self.vault = vault
        self.item = item
        self.site = site
        self.page = page
        self.fields = fields
    }
}

public struct NewItem: Codable {
    public enum Kind: String, Codable, CaseIterable { case login, api }

    public var kind: Kind
    public var vault: String
    public var title: String
    public var url: String?
    public var username: String?
    public var hostname: String?
    public var secret: String?
    public var recipe: PasswordRecipe?
    public var allowsDuplicate = false

    public init(kind: Kind, vault: String, title: String) {
        self.kind = kind
        self.vault = vault
        self.title = title
    }
}

/// A password change has two sides. The new password is stored first, used on the website, and only
/// then becomes the main password, so a failure on either side never loses it.
public enum PasswordStep: String, Codable {
    case replace, stage, commit, discard

    var label: String {
        switch self {
        case .replace: return "更新密码"
        case .stage: return "保存待启用密码"
        case .commit: return "启用新密码"
        case .discard: return "放弃新密码"
        }
    }
}

public struct FieldEdit: Codable, Equatable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct ItemEdit: Codable {
    public var vault: String
    public var item: String
    public var title: String?
    public var url: String?
    public var username: String?
    public var section: String?
    /// Visible text. These values were already on a command line.
    public var texts: [FieldEdit] = []
    /// Hidden values from standard input.
    public var secrets: [FieldEdit] = []
    public var allowsNewFields = false
    public var password: PasswordStep?
    public var recipe: PasswordRecipe?
    /// The user confirmed that this login has no passkey.
    public var hasNoPasskey = false

    public init(vault: String, item: String) {
        self.vault = vault
        self.item = item
    }
}

/// What the user may know about a write.
public struct Receipt: Codable, Equatable {
    public var itemID: String
    public var title: String
    public var version: Int?
    public var notes: [String]
}

// MARK: - Messages between a command and its broker

enum Control: String, Codable { case ping, end, stop }

struct Envelope: Codable {
    var task: String
    var conversation: String?
    var control: Control?
    var job: Job?
    var reason: String?
    var project: String?
}

public enum Reply: Codable {
    case done, signedIn
    case values([String: String])
    case sshStatus(uptimeSeconds: UInt64, totalKiB: UInt64, freeKiB: UInt64)
    case login([String: String])
    case audit([[String:String]])
    case vaultNames([String])
    case matchCount(Int)
    case written(Receipt)
    case failed(Failure)

    func answers(_ job: Job) -> Bool {
        switch (self, job) {
        case (.failed, _), (.audit, .audit), (.vaultNames, .vaultInfo),
             (.written, .create), (.written, .edit), (.signedIn, .website): return true
        case (.sshStatus(let uptime, let total, let free), .values(let request)):
            return request.ssh != nil && uptime < 3_155_760_000 && total > 0 && free <= total
        case (.values(let values), .values(let request)):
            return request.ssh == nil && Set(values.keys) == Set(request.references.map(\.description))
        case (.matchCount(let n), .login(let login)): return login.lookupOnly && n >= 0
        case (.login(let values), .login(let login)):
            return !login.lookupOnly && login.delivery == nil && login.frameBinding == nil &&
                Set(values.keys) == Set(login.fields.map(\.rawValue))
        case (.done, .login(let login)):
            return !login.lookupOnly && (login.delivery != nil || login.frameBinding != nil)
        case (.signedIn, .login(let login)): return login.delivery != nil
        default: return false
        }
    }
}
