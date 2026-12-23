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

    init(vault: String, item: String) {
        self.vault = Part(vault)
        self.item = Part(item)
    }

    func mayBe(_ other: ItemKey) -> Bool { vault.mayBe(other.vault) && item.mayBe(other.item) }
}

/// Everything a task can ask its broker to do with 1Password.
public enum Job: Codable {
    case values(ValuesJob)
    case login(LoginJob)
    case create(NewItem)
    case edit(ItemEdit)

    var vaults: [String] {
        switch self {
        case .values(let job): return job.references.map(\.vault)
        case .login(let job): return [job.vault]
        case .create(let job): return [job.vault]
        case .edit(let job): return [job.vault]
        }
    }

    var fieldsAsked: Int {
        switch self {
        case .values(let job): return job.references.count
        case .login(let job): return job.fields.count
        case .create, .edit: return 0
        }
    }

    /// Requests share a read only when fields, delivery target and page are the same. Task, identity and
    /// permission are the same by construction, because every task has its own broker. Writes never share.
    var mergeKey: String? {
        switch self {
        case .values(let job):
            return "values\n\(job.program)\n" + Set(job.references.map(\.description)).sorted().joined(separator: "\n")
        case .login(let job):
            return "login\n\(job.vault)\n\(job.item)\n\(job.site)\n\(job.page)\n" + job.fields.map(\.rawValue).sorted().joined(separator: ",")
        case .create, .edit:
            return nil
        }
    }

    /// The items a job touches. A refusal covers them for the whole chat.
    var itemKeys: Set<ItemKey> {
        switch self {
        case .values(let job): return Set(job.references.map { ItemKey(vault: $0.vault, item: $0.item) })
        case .login(let job): return [ItemKey(vault: job.vault, item: job.item)]
        case .create(let item): return [ItemKey(vault: item.vault, item: item.title)]
        case .edit(let change): return [ItemKey(vault: change.vault, item: change.item)]
        }
    }

    /// The exact request without any value. Correcting a name makes it a different one. Stored only as a hash.
    var requestKey: String {
        var parts: [String]
        switch self {
        case .values(let job):
            parts = ["values"] + Set(job.references.map(\.description)).sorted()
        case .login(let job):
            parts = ["login", job.vault, job.item] + job.fields.map(\.rawValue).sorted()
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
        case .values:
            break
        case .login(let job):
            try TextRules.name(job.vault, "保险库")
            try TextRules.name(job.item, "条目")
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
        case .values: return "读取字段"
        case .login: return "读取登录信息"
        case .create: return "新建条目"
        case .edit(let job): return job.password?.label ?? "修改条目"
        }
    }

    var target: String {
        switch self {
        case .values(let job): return (job.program as NSString).lastPathComponent
        case .login(let job): return job.site.description
        case .create, .edit: return "1Password"
        }
    }

    /// Item names for the card. Long lists are shortened.
    var items: String {
        let names: [String]
        switch self {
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
    /// One per variable, so the same field may appear more than once.
    public var references: [SecretReference]
    public var program: String

    public init(references: [SecretReference], program: String) {
        self.references = references
        self.program = program
    }
}

public struct LoginJob: Codable {
    public var vault: String
    public var item: String
    public var site: WebOrigin
    public var page: String
    public var fields: [LoginField]

    public init(vault: String, item: String, site: WebOrigin, page: String, fields: [LoginField]) {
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
    case done
    case values([String: String])
    case login([String: String])
    case written(Receipt)
    case failed(Failure)
}
