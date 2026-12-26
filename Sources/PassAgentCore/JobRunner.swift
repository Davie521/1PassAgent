import Foundation

/// Carries out one job with the 1Password CLI. Values stay in memory and only go back to the caller.
final class JobRunner {
    private enum Kind { case read, lookup, write }

    private let scope: Scope
    private let settings: Settings
    private let tools: Toolset
    private let environment: Environment
    private let terminal: PrivateTerminal
    private let content: CardContent
    private let interruption: (_ isWriting: Bool) -> Failure?
    private let count: ((inout Tally) -> Void) -> Void
    private var card: CardSession?
    private let secondFactor: SecondFactor
    private let verify: () throws -> Void

    func checkDelivery() throws {
        if let reason = interruption(false) { throw reason }
        try verify()
    }

    init(
        scope: Scope, settings: Settings, tools: Toolset, environment: Environment, terminal: PrivateTerminal,
        secondFactor: SecondFactor, verify: @escaping () throws -> Void,
        content: CardContent, interruption: @escaping (_ isWriting: Bool) -> Failure?, count: @escaping ((inout Tally) -> Void) -> Void
    ) {
        self.scope = scope
        self.settings = settings
        self.tools = tools
        self.environment = environment
        self.terminal = terminal
        self.content = content
        self.secondFactor = secondFactor
        self.verify = verify
        self.interruption = interruption
        self.count = count
    }

    func run(_ job: Job) throws -> Reply {
        try checkDelivery()
        try settings.checkAccess(job)
        defer {
            if let sight = card?.finish(), sight != (0, 0) {
                count { $0.promptsSeen += sight.seen; $0.promptsUnclear += sight.unclear }
            }
        }
        switch job {
        case .audit(let names):
            let targets = try names.map { name -> (String, Identity) in
                let identity = try settings.identity(for: name, in: scope)
                if case .service = identity, !scope.unattended { throw Failure(.scope, "服务账户盘点必须用 --unattended。") }
                if case .personal = identity { try checkPersonalAccess([name]) }
                return (name, identity)
            }
            var rows: [[String:String]] = []
            for (name, who) in targets {
                let vault = settings.resolve(name)
                let data = try call(who, ["item", "list", "--vault", vault, "--format", "json"], as: .lookup)
                if scope.linkIndex == true {
                    guard scope.unattended, case .service = who else { throw Failure(.scope, "定位只支持服务账户。") }
                    rows += try LinkMetadata.entries(data, name: name, vaultID: vault)
                } else {
                    rows += try DirectoryAudit.summarize(data, vault: name)
                }
            }
            return .audit(rows)
        case .vaultInfo(let ids):
            let targets = try ids.map { id -> (String, Identity) in
                let identity = try settings.identity(for: id, in: scope)
                guard scope.unattended, case .service = identity else { throw Failure(.scope, "仅支持服务账户。") }
                return (id, identity)
            }
            return .vaultNames(try targets.map { id, identity in
                let data = try call(identity, ["vault", "get", id, "--format", "json"], as: .lookup)
                guard let info = try? JSONDecoder().decode(VaultInfo.self, from: data), info.id == id else {
                    throw Failure(.unavailable, "保险库编号没有通过核对。", cause: .failed)
                }
                return try TextRules.name(info.name, "库名")
            })
        case .values(let job): return .values(try values(job))
        case .login(let job): return try login(job)
        case .website(let request):
            do { return try websiteLogin(request) }
            catch let error as Failure {
                // The page and the resolved login are not caller-provided metadata. Neither
                // page reports nor item/field names belong in task history or CLI output.
                let message: String
                switch error.kind {
                case .conflict: message = "未能唯一确定网站登录条目或所需字段，已停止。"
                case .scope: message = "自动登录的许可或绑定不符，已停止。"
                case .page: message = "无法核实登录页面、步骤或账号，未重复提交。"
                case .stopped: message = "自动登录已停止，未重复提交。"
                default: message = "自动登录未完成，未切换账户，请先核实网站状态。"
                }
                throw Failure(error.kind, message, cause: error.cause ?? .failed)
            }
        case .create(var job):
            job.vault = settings.resolve(job.vault)
            return .written(try create(job))
        case .edit(var job):
            job.vault = settings.resolve(job.vault)
            return .written(try edit(job))
        }
    }

    // MARK: Calling the CLI

    private func call(_ identity: Identity, _ arguments: [String], input: Data? = nil, as kind: Kind) throws -> Data {
        let op = try tools.genuineOp()
        let launch: Launch
        let limit: TimeInterval
        switch identity {
        case .personal(let account):
            // A service account never causes a prompt, so only personal calls need the card.
            if card == nil { card = try CardSession(path: tools.card, content: content, environment: environment) }
            let options = account.map { ["--account", $0] } ?? []
            launch = Launch(path: op, arguments: arguments + options, environment: environment)
            limit = tools.personalLimit
        case .service(let name):
            if let account = settings.serviceAccounts.first(where: { $0.name == name && $0.opWhyKeychain == true }) {
                let helper = try ExistingKeychain.path(account, environment: environment, op: op)
                guard ExistingKeychain.allows(arguments, vaults: account.vaults), input == nil else {
                    throw Failure(.scope, "本机兼容组件只允许在授权范围内查询库名、登录目录和指定条目。")
                }
                launch = Launch(path: helper, arguments: ["--exec", op] + arguments, environment: environment)
            } else {
                launch = Launch(path: tools.keychain, arguments: ["--exec", name, op] + arguments, environment: environment)
            }
            limit = tools.serviceLimit
        }
        try checkDelivery()
        count {
            switch kind {
            case .read: $0.reads += 1
            case .lookup: $0.lookups += 1
            case .write: $0.writes += 1
            }
        }
        terminal.clear()
        var reason: Failure?
        let result = try capture(launch, input: input, limit: limit) {
            reason = interruption(kind == .write)
            return reason != nil || card?.isRunning == false || terminal.question != nil
        }
        switch result.end {
        case .exited(0):
            if result.outputTruncated {
                if kind == .write { throw Self.unknownWrite("写入回执超过容量上限", .failed) }
                throw Failure(.unavailable, "1Password CLI 结果过大，未使用不完整内容。", cause: .failed)
            }
            return result.output
        case .exited:
            guard let failure = Self.diagnose(result.diagnostics) else {
                // The CLI may have saved the change and failed afterwards, for example on the network.
                if kind == .write { throw Self.unknownWrite("1Password CLI 在写入时报告失败", .failed) }
                throw Failure(.unavailable, "1Password CLI 报告失败。" + Self.noFallback(identity), cause: .failed)
            }
            throw Failure(failure.kind, failure.message + Self.noFallback(identity), cause: failure.cause)
        case .interrupted where reason == nil && terminal.question != nil:
            // It asks before it does anything, so even a write has not happened.
            throw Self.diagnose(Data(terminal.question!.utf8))
                ?? Failure(.unavailable, "1Password CLI 在等待手动输入，这里无法回答，已停止。", cause: .failed)
        case .timedOut where kind == .write, .interrupted where kind == .write:
            throw Self.unknownWrite("写入没有等到结果", reason?.cause ?? .timedOut)
        case .timedOut:
            throw Failure(.stopped, "等待 1Password 超过 \(Int(limit)) 秒。", cause: .timedOut)
        case .interrupted:
            throw reason ?? Failure(.stopped, "用途卡中途退出。", cause: .failed)
        }
    }

    private static func unknownWrite(_ what: String, _ cause: StopCause) -> Failure {
        Failure(.uncertain, what + "，可能已经生效。请先在 1Password 里核实，不要直接重做。", cause: cause)
    }

    private static func noFallback(_ identity: Identity) -> String {
        if case .service = identity { return "没有改用个人账户。" }
        return ""
    }

    /// Errors the CLI reports before it changes anything. Nil for all others.
    /// Its own text may contain names from other items, so it is classified and then dropped.
    static func diagnose(_ diagnostics: Data) -> Failure? {
        let text = String(decoding: diagnostics, as: UTF8.self)
        func says(_ parts: String...) -> Bool { parts.contains { text.localizedCaseInsensitiveContains($0) } }
        if says("1passagent-keychain：") {
            return Failure(.unavailable, "钥匙串没有交出服务账户的令牌。请运行 1passagent doctor 检查。", cause: .failed)
        }
        if says("authorization prompt dismissed", "authorization timeout") {
            return Failure(.stopped, "这次 1Password 授权没有获得批准。", cause: .denied)
        }
        if says("no accounts configured", "not currently signed in", "not signed in") {
            return Failure(.unavailable, "1Password CLI 还没有可用的账户。", cause: .failed)
        }
        if says("app is locked", "desktop app") {
            return Failure(.unavailable, "连不上 1Password 桌面应用。请确认它已打开、已解锁，并开启了 CLI 集成。", cause: .failed)
        }
        if says("multiple accounts", "select account") {
            return Failure(.usage, "这台 Mac 上有多个 1Password 账户，请用 --account 写明用哪一个。", cause: .failed)
        }
        if says("more than one item matches") {
            return Failure(.conflict, "有多个同名条目。请改用条目编号。", cause: .failed)
        }
        if says("isn't an item", "isn't a vault", "isn't a field", "does not have a field", "could not find", "not found") {
            return Failure(.conflict, "找不到指定的保险库、条目或字段。", cause: .failed)
        }
        if says("unknown flag", "unknown command") {
            return Failure(.unavailable, "1Password CLI 版本过旧，请更新。", cause: .failed)
        }
        if says("enter the password", "authentication code") {
            return Failure(.unavailable, "1Password CLI 要求手动输入主密码。请在 1Password 应用里开启 CLI 集成，改用指纹授权。", cause: .failed)
        }
        if says("error initializing client") { return Failure(.unavailable, "1Password CLI 没有连上账户。", cause: .failed) }
        return nil
    }

    // MARK: Reading

    private func values(_ job: ValuesJob) throws -> [String: String] {
        // Plain inject output has no field type. A label or ID alone cannot rule out an OTP seed.
        let plan = try ReadPlan(job.references, requiresFieldTypes: true, resolveVault: settings.resolve) {
            try settings.identity(for: $0, in: scope)
        }
        count { $0.fieldsMerged += job.references.count - plan.uniqueCount }
        var found = Dictionary<String, String>(minimumCapacity: plan.uniqueCount)
        for step in plan.steps {
            guard case .item(let identity, let vault, let item, let references) = step else {
                throw Failure(.scope, "不允许交付未核对类型的字段。")
            }
            let document = try open(item, in: vault, as: identity)
            // ItemDocument.value validates both field type and deliverability.
            for reference in references { found[reference.description] = try document.value(of: reference) }
        }
        return found
    }

    private func open(_ item: String, in vault: String, as identity: Identity) throws -> ItemDocument {
        try TextRules.name(item, "条目")
        let document = try ItemDocument(call(identity, ["item", "get", item, "--vault", vault, "--format", "json"], as: .read))
        guard let info = document.root["vault"] as? [String: Any],
              info["id"] as? String == vault || (!TextRules.isID(vault) && TextRules.isSame(info["name"] as? String ?? "", vault)),
              document.id == item || (!TextRules.isID(item) && TextRules.isSame(document.title, item)) else {
            throw Failure(.scope, "返回的保险库或条目与请求不符，已停止。", cause: .failed)
        }
        return document
    }

    private func login(_ job: LoginJob) throws -> Reply {
        if let request = job.delivery {
            return try boundLogin(job, request: request)
        }
        guard (job.additionalVaults.isEmpty && !job.lookupOnly) || scope.unattended else {
            throw Failure(.scope, "多库或仅查目录必须限定为服务账户。")
        }
        let vaults = try job.discoverPersonal ? [personalVault()] : job.searchVaults.map(settings.resolve)
        let targets = try vaults.map { vault -> (String, Identity) in
            let identity = try job.discoverPersonal ? Identity.personal(account: scope.account) : settings.identity(for: vault, in: scope)
            if job.automatic, case .personal = identity, !job.discoverPersonal {
                try checkPersonalAccess([vault])
            }
            return (vault, identity)
        }
        var found: [(String, Identity, String)] = []
        for (vault, identity) in targets {
            let ids = try job.automatic ? matchingLogins(job.site, vault: vault, identity: identity) : [job.item]
            found += ids.map { (vault, identity, $0) }
        }
        if job.lookupOnly { return .matchCount(found.count) }
        guard found.count == 1, let (vault, identity, item) = found.first else {
            throw Failure(.conflict, "该网站有 \(found.count) 条匹配的登录记录，未读取密码或填写。")
        }
        let document = try open(item, in: vault, as: identity)
        if job.automatic {
            guard document.id == item, document.category == "LOGIN" else {
                throw Failure(.page, "登录条目已变化，未填写。")
            }
        }
        if let expected = job.expectedUsername {
            guard try document.value(of: .username) == expected else {
                throw Failure(.page, "登录条目与目标账号不一致，未填写。")
            }
        }
        // Checked here, so a mismatch never leaves the broker.
        guard document.sites.contains(job.site) else {
            throw Failure(.page, "条目“\(job.item)”没有登记 \(job.site)，没有交付凭据。相似域名和上级域名都不算。")
        }
        return .login(try Dictionary(uniqueKeysWithValues: job.fields.map { ($0.rawValue, try document.value(of: $0)) }))
    }

    /// In this flow the broker owns the page checks and delivery. The socket carries only .done.
    private func boundLogin(_ job: LoginJob, request: LoginPage.Request) throws -> Reply {
        let vault = settings.resolve(job.vault)
        let identity = try settings.identity(for: vault, in: scope)
        switch identity {
        case .personal:
            try checkPersonalAccess([job.vault, vault])
        case .service:
            guard scope.unattended, settings.otpVaults?.contains(where: { TextRules.isSame(settings.resolve($0), vault) }) == true else {
                throw Failure(.scope, "服务账户需要明确的 otp_vaults 和 --unattended 许可。")
            }
        }
        let page = LoginPage(browser: Browser(port: tools.browserPort), request: request)
        // Only the broker inspects a bound delivery. It picks the actual tab, pins it
        // across steps and checks Chrome's address again immediately before sending.
        let visit: LoginPage.Visit
        switch try page.inspect(requireBrowserOrigin: true) {
        case .signedIn: return .signedIn
        case .challenge: throw Failure(.page, "页面仍需验证，未填写登录信息。")
        case .needsLogin(let current): visit = current
        }
        guard visit.sendsTo == nil else {
            throw Failure(.page, "表单提交目标与登录网站不同，未读取或填写。")
        }
        try secondFactor.begin(job, request: request, visit: visit)
        let document = try open(job.item, in: vault, as: identity)
        try deliverLogin(job, document: document, identity: identity, vault: vault, page: page, visit: visit)
        return .done
    }

    /// All discovery, identity binding, submission and final confirmation run on the
    /// same serial worker. The successful reply never contains login fields or IDs.
    private func websiteLogin(_ request: WebsiteLogin) throws -> Reply {
        try request.validate()
        guard scope.isWebsiteLogin, scope.unattended, scope.account == nil, !scope.mayWrite,
              try settings.loginVault() == request.vault else { throw Failure(.scope, "自动登录未获授权。") }
        let vault = settings.resolve(request.vault)
        let identity = try settings.identity(for: vault, in: scope)
        guard case .service = identity else { throw Failure(.scope, "仅支持服务身份。") }

        let tab = try WebsiteTab(request, browser: Browser(port: tools.browserPort))
        var stage = try tab.observe(after: nil, username: nil, check: checkDelivery)
        guard stage == .username || stage == .credentials else {
            throw Failure(.page, "请从明确的用户名登录步骤开始。")
        }
        var item: String?
        var username: String?
        // The longest permitted sequence is username → password → authenticator.
        for _ in 0..<3 {
            try checkDelivery()
            let form = try tab.inspect(stage, username: username)
            var job = LoginJob(vault: vault, item: item ?? "待匹配", site: request.site,
                               page: tab.page, fields: form.page.fields(for: form.visit))
            try secondFactor.begin(job, request: form.request, visit: form.visit)
            if item == nil {
                let ids = try matchingLogins(request.site, vault: vault, identity: identity)
                guard ids.count == 1, let id = ids.first, TextRules.isID(id) else {
                    throw Failure(.conflict, "登录条目不唯一。")
                }
                item = id
            }
            guard let item else { throw Failure(.scope, "未绑定条目。") }
            job.item = item
            count { $0.fieldsAsked += job.fields.count }
            // Discard each document after the corresponding step. A later step must
            // fetch the same ID and validate its version, site and login name again.
            do {
                let document = try open(item, in: vault, as: identity)
                if username == nil { username = try TextRules.name(document.value(of: .username), "登录账号") }
                job.expectedUsername = username
                try deliverLogin(job, document: document, identity: identity, vault: vault,
                                 page: form.page, visit: form.visit)
            }
            let next = try tab.observe(after: stage, username: username, check: checkDelivery)
            switch (stage, next) {
            case (.username, .password), (.password, .otp), (.credentials, .otp):
                stage = next
            case (.password, .signedIn), (.credentials, .signedIn), (.otp, .signedIn):
                return .signedIn
            default:
                throw Failure(.page, "登录步骤不符合预期，不再提交。")
            }
        }
        throw Failure(.page, "登录步骤超出范围，已停止。")
    }

    /// Explicit and website-only workflows share the same OTP and version checks.
    private func deliverLogin(_ job: LoginJob, document: ItemDocument, identity: Identity, vault: String,
                              page: LoginPage, visit: LoginPage.Visit) throws {
        try secondFactor.validate(document, for: job)
        if job.fields == [.otp] {
            let format = try OTPFormat(document)
            let window = try format.window {
                if let reason = self.interruption(false) { throw reason }
                try self.secondFactor.checkTime()
            }
            let bytes = try call(identity, ["item", "get", document.id, "--vault", vault, "--otp"], as: .read)
            guard window.contains(Date().timeIntervalSince1970) else {
                throw Failure(.stopped, "动态验证码临近过期，已停止。", cause: .timedOut)
            }
            let code = try format.parse(bytes)
            // The OTP response carries no item metadata. Check for a concurrent edit before delivery.
            let after = try open(document.id, in: vault, as: identity)
            try secondFactor.validate(after, for: job)
            try page.fill(["otp": code, "username": job.expectedUsername ?? ""], in: visit, window: window) {
                try self.checkDelivery()
                try self.secondFactor.checkTime()
            }
        } else {
            // Explicit two-factor tasks retain their original precondition. An automatically
            // discovered password-only site need not have a TOTP field unless challenged.
            if !scope.isWebsiteLogin { _ = try OTPFormat(document) }
            var fields = try Dictionary(uniqueKeysWithValues: job.fields.map { ($0.rawValue, try document.value(of: $0)) })
            if scope.isWebsiteLogin { fields["username"] = job.expectedUsername }
            try page.fill(fields, in: visit, beforeSend: checkDelivery)
            if job.fields.contains(.password) { secondFactor.passwordFilled() }
        }
    }

    // MARK: Login discovery. Keep the directory and the selected ID inside the broker.
    private struct VaultInfo: Decodable { let id, name: String }
    private struct LoginInfo: Decodable {
        struct Link: Decodable { let href: String? }
        let id: String
        struct Vault: Decodable { let id: String }
        let category: String
        let urls: [Link]?
        let vault: Vault?
    }

    private func checkPersonalAccess(_ names: [String]) throws {
        struct Legacy: Decodable { let vaults: [String] }
        var serviceVaults = settings.serviceAccounts.flatMap(\.vaults)
        let file = URL(fileURLWithPath: try homeDirectory(environment)).appendingPathComponent(".op-why/service.json")
        if let data = try TaskStore.readPrivateFile(file.path) {
            guard let config = try? JSONDecoder().decode(Legacy.self, from: data) else {
                throw Failure(.scope, "无法核对原服务账户范围，已停止。")
            }
            serviceVaults += config.vaults
        }
        guard !names.contains(where: { name in serviceVaults.contains { TextRules.isSame($0, name) } }) else {
            throw Failure(.scope, "此库需使用服务账户，未从个人账户访问条目。")
        }
    }

    private func personalVault() throws -> String {
        guard !scope.unattended, scope.discoverPersonal == true else { throw Failure(.scope, "不允许查询个人库。") }
        let data = try call(.personal(account: scope.account), ["vault", "list", "--format", "json"], as: .lookup)
        guard let vaults = try? JSONDecoder().decode([VaultInfo].self, from: data) else {
            throw Failure(.unavailable, "无法识别保险库目录。", cause: .failed)
        }
        let aliases = ["personal", "private", "个人", "私人", "个人保险库", "私人保险库"]
        let found = vaults.filter { aliases.contains($0.name.lowercased()) }
        guard found.count == 1, let vault = found.first else {
            throw Failure(.conflict, "无法唯一确定个人库，未查询任何条目。")
        }
        try checkPersonalAccess([vault.name, vault.id])
        return try TextRules.name(vault.id, "保险库编号")
    }

    private func matchingLogins(_ site: WebOrigin, vault: String, identity: Identity) throws -> [String] {
        let data = try call(identity, ["item", "list", "--vault", vault, "--categories", "Login",
                                       "--format", "json"], as: .lookup)
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let items = ["", "null"].contains(text) ? [] : try? JSONDecoder().decode([LoginInfo].self, from: data) else {
            throw Failure(.unavailable, "无法识别登录目录。", cause: .failed)
        }
        if scope.isWebsiteLogin, !items.allSatisfy({ $0.vault?.id == vault }) {
            throw Failure(.scope, "登录目录所属库不符。")
        }
        let found = items.filter { entry in
            entry.category == "LOGIN" && (entry.urls ?? []).contains { link in
                guard let href = link.href else { return false }
                return (try? WebOrigin(href, assumingHTTPS: true)) == site
            }
        }
        return try found.map { try TextRules.name($0.id, "登录条目编号") }
    }

    // MARK: Writing

    private struct Listed: Decodable { let id: String, title: String, category: String? }

    private func list(_ vault: String, as identity: Identity) throws -> [Listed] {
        let output = try call(identity, ["item", "list", "--vault", vault, "--format", "json"], as: .lookup)
        // An empty vault prints nothing or "null".
        if ["", "null"].contains(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) { return [] }
        guard let items = try? JSONDecoder().decode([Listed].self, from: output) else {
            throw Failure(.unavailable, "1Password CLI 返回了无法识别的内容。", cause: .failed)
        }
        return items
    }

    /// Writes always use the personal account the user is present for.
    private var writer: Identity { .personal(account: scope.account) }

    private func create(_ item: NewItem) throws -> Receipt {
        let same = try list(item.vault, as: writer).filter { TextRules.isSame($0.title, item.title) }
        guard same.isEmpty || item.allowsDuplicate else {
            throw Failure(.conflict, "保险库“\(item.vault)”里已有 \(same.count) 个同名条目"
                + "（\(same.map(\.id).joined(separator: "、"))），没有新建，也没有覆盖。")
        }
        guard let secret = item.recipe?.generate() ?? item.secret, !secret.isEmpty else {
            throw Failure(.usage, "缺少新条目的隐藏字段。")
        }
        let document = try ItemDocument.new(
            item.kind, username: item.username, hostname: item.hostname, secret: secret)
        var arguments = ["item", "create", "-", "--vault", item.vault, "--title", item.title]
        if let url = item.url { arguments += ["--url", url] }
        let saved = try written(call(writer, arguments + ["--format", "json"], input: document, as: .write))
        guard saved.title == item.title, saved.category == (item.kind == .login ? "LOGIN" : "API_CREDENTIAL"),
              item.url.map(saved.leads(to:)) ?? true, !saved.id.isEmpty,
              saved.confirmsCreation(item, secret: secret) else {
            throw Self.unknownWrite("新建条目与预期不符", .failed)
        }
        return Receipt(itemID: saved.id, title: saved.title, version: saved.version, notes: [])
    }

    private func written(_ output: Data) throws -> ItemDocument {
        guard let document = try? ItemDocument(output) else {
            throw Failure(.uncertain, "1Password 接受了写入，但没有返回可核对的结果。请先在 1Password 里核实。", cause: .failed)
        }
        return document
    }

    /// `[section.]field` with everything escaped that the CLI would read as syntax.
    private static func fieldPath(_ name: String, in section: String?) -> String {
        func escaped(_ text: String) -> String {
            text.map { "\\.=".contains($0) ? "\\\($0)" : String($0) }.joined()
        }
        return (section.map { escaped($0) + "." } ?? "") + escaped(name)
    }

    private func edit(_ change: ItemEdit) throws -> Receipt {
        let matches = try list(change.vault, as: writer).filter { $0.id == change.item || $0.title == change.item }
        guard let target = matches.first else {
            throw Failure(.conflict, "保险库“\(change.vault)”里没有这个条目，没有修改。")
        }
        guard matches.count == 1 else {
            throw Failure(.conflict, "有 \(matches.count) 个同名条目，没有修改。请用编号指定："
                + matches.map(\.id).joined(separator: "、") + "。")
        }
        // Hidden values may only travel in a JSON document, and such an edit drops a passkey. The CLI
        // does not say whether one exists, so the user has to.
        let sendsDocument = !change.secrets.isEmpty || [.replace, .stage, .commit].contains(change.password)
        guard !sendsDocument || target.category != "LOGIN" || change.hasNoPasskey else {
            throw Failure(.scope, "修改登录条目的隐藏字段会清除其中的通行密钥。请先在 1Password 里确认"
                + "“\(target.title)”没有通行密钥，再加上 --no-passkey。没有修改。")
        }

        let before = try open(target.id, in: change.vault, as: writer)
        guard before.id == target.id, before.category == target.category, !before.category.isEmpty else {
            throw Failure(.scope, "目标编号或条目类型已变化，没有修改。")
        }
        var document = before
        var options: [String] = [], assignments: [String] = [], notes: [String] = []
        if let title = change.title { options += ["--title", title] }
        if let url = change.url { options += ["--url", url] }
        if let username = change.username {
            try document.set("username", in: nil, to: username, concealed: false, allowsNew: false)
            assignments.append("username=" + username)
        }
        for text in change.texts {
            // The CLI needs the section of a field, also when the caller did not name it.
            let section = try document.set(
                text.name, in: change.section, to: text.value, concealed: false, allowsNew: change.allowsNewFields)
            if let section { try TextRules.fieldName(section, "字段所在分区") }
            assignments.append(Self.fieldPath(text.name, in: section) + "=" + text.value)
        }
        for secret in change.secrets {
            try document.set(secret.name, in: change.section, to: secret.value, concealed: true, allowsNew: change.allowsNewFields)
        }
        switch change.password {
        case .replace:
            guard let recipe = change.recipe else { throw Failure(.usage, "缺少密码要求。") }
            try document.setPassword(recipe.generate())
        case .stage:
            guard let recipe = change.recipe else { throw Failure(.usage, "缺少密码要求。") }
            guard !before.hasStagedPassword else {
                throw Failure(.conflict, "这个条目已有一个待启用的新密码，没有覆盖。请先确认网站用的是哪个密码，再启用或放弃它。")
            }
            try document.set(ItemDocument.stagingField, in: ItemDocument.stagingSection, to: recipe.generate(),
                             concealed: true, allowsNew: true)
            notes.append("主密码没有变。网站确认改密后，再用 --commit-password 启用新密码。")
        case .commit:
            try document.setPassword(before.value(of: .newPassword))
        case .discard:
            guard before.hasStagedPassword else { throw Failure(.conflict, "这个条目没有待启用的新密码。") }
        case nil:
            break
        }

        var after = before
        let hasOtherChanges = sendsDocument || !options.isEmpty || !assignments.isEmpty
        if hasOtherChanges {
            after = try save(target.id, in: change.vault, options + assignments, document: sendsDocument ? document : nil)
            try confirm(after, keeps: before, except: document.touched)
            guard after.has(document.touched, as: document), change.title == nil || after.title == change.title,
                  change.url.map(after.leads(to:)) ?? true else {
                throw Failure(.uncertain, "1Password 没有报告错误，但修改没有出现在条目里。请先在 1Password 里核实。", cause: .failed)
            }
        }
        if change.password == .commit || change.password == .discard {
            // Only now. Before this point the staged field may be the only copy of the password in use.
            let path = Self.fieldPath(ItemDocument.stagingField, in: ItemDocument.stagingSection), saved = after
            let prefix = change.password == .commit ? "新密码已经启用，" : hasOtherChanges ? "其他修改已经保存，" : ""
            do {
                after = try save(target.id, in: change.vault, [path + "[delete]"], document: nil)
                try confirm(after, keeps: saved, except: saved.stagedFieldIDs)
            } catch let failure as Failure {
                let cleanup = failure.kind == .uncertain ? "待启用字段清理结果未知。" : "未确认待启用字段已清理。"
                throw Failure(failure.kind, prefix + cleanup + failure.message, cause: failure.cause)
            }
            if after.hasStagedPassword {
                throw Failure(.uncertain, prefix + "回执仍有待启用字段，请先核实，不要重做。", cause: .failed)
            }
        }
        return Receipt(itemID: after.id, title: after.title, version: after.version, notes: notes)
    }

    private func confirm(_ after: ItemDocument, keeps before: ItemDocument, except changed: Set<String>) throws {
        guard after.keepsOtherFields(of: before, except: changed) else {
            throw Failure(.uncertain, "写入已完成，但其他字段和修改前不一致。请在 1Password 的历史记录里核对。", cause: .failed)
        }
    }

    private func save(_ id: String, in vault: String, _ changes: [String], document: ItemDocument?) throws -> ItemDocument {
        let output = try call(
            writer, ["item", "edit", id, "--vault", vault] + changes + ["--format", "json"], input: document?.encoded(), as: .write)
        let saved = try written(output)
        guard saved.id == id else { throw Self.unknownWrite("1Password 返回了另一个条目", .failed) }
        return saved
    }
}
