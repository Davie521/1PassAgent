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

    init(
        scope: Scope, settings: Settings, tools: Toolset, environment: Environment, terminal: PrivateTerminal,
        content: CardContent, interruption: @escaping (_ isWriting: Bool) -> Failure?, count: @escaping ((inout Tally) -> Void) -> Void
    ) {
        self.scope = scope
        self.settings = settings
        self.tools = tools
        self.environment = environment
        self.terminal = terminal
        self.content = content
        self.interruption = interruption
        self.count = count
    }

    func run(_ job: Job) throws -> Reply {
        defer {
            if let sight = card?.finish(), sight != (0, 0) {
                count { $0.promptsSeen += sight.seen; $0.promptsUnclear += sight.unclear }
            }
        }
        switch job {
        case .values(let job): return .values(try values(job))
        case .login(let job): return .login(try login(job))
        case .create(let job): return .written(try create(job))
        case .edit(let job): return .written(try edit(job))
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
            launch = Launch(path: tools.keychain, arguments: ["--exec", name, op] + arguments, environment: environment)
            limit = tools.serviceLimit
        }
        if let reason = interruption(false) { throw reason }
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
        let plan = try ReadPlan(job.references) { try settings.identity(for: $0, in: scope) }
        let unique = Set(job.references)
        count { $0.fieldsMerged += job.references.count - unique.count }
        var found: [SecretReference: String] = [:]
        for step in plan.steps {
            switch step {
            case .batch(let identity, let references):
                let batch = InjectBatch(references)
                let output = try call(identity, ["inject"], input: batch.template, as: .read)
                guard let values = batch.values(from: output) else {
                    throw Failure(.unavailable, "1Password CLI 返回了无法识别的内容。", cause: .failed)
                }
                found.merge(values) { first, _ in first }
            case .item(let identity, let vault, let item, let references):
                let document = try open(item, in: vault, as: identity)
                for reference in references { found[reference] = try document.value(of: reference) }
            }
        }
        return try Dictionary(uniqueKeysWithValues: unique.map { reference in
            (reference.description, try ItemDocument.deliverable(found[reference], "字段“\(reference.field)”"))
        })
    }

    private func open(_ item: String, in vault: String, as identity: Identity) throws -> ItemDocument {
        try ItemDocument(call(identity, ["item", "get", item, "--vault", vault, "--format", "json"], as: .read))
    }

    private func login(_ job: LoginJob) throws -> [String: String] {
        let document = try open(job.item, in: job.vault, as: settings.identity(for: job.vault, in: scope))
        // Checked here, so a mismatch never leaves the broker.
        guard document.sites.contains(job.site) else {
            throw Failure(.page, "条目“\(job.item)”没有登记 \(job.site)，没有交付凭据。相似域名和上级域名都不算。")
        }
        return try Dictionary(uniqueKeysWithValues: job.fields.map { ($0.rawValue, try document.value(of: $0)) })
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
        let same = try list(item.vault, as: writer).filter { $0.title == item.title }
        guard same.isEmpty || item.allowsDuplicate else {
            throw Failure(.conflict, "保险库“\(item.vault)”里已有 \(same.count) 个同名条目"
                + "（\(same.map(\.id).joined(separator: "、"))），没有新建，也没有覆盖。")
        }
        let document = try ItemDocument.new(
            item.kind, username: item.username, hostname: item.hostname, secret: item.recipe?.generate() ?? item.secret)
        var arguments = ["item", "create", "-", "--vault", item.vault, "--title", item.title]
        if let url = item.url { arguments += ["--url", url] }
        let saved = try written(call(writer, arguments + ["--format", "json"], input: document, as: .write))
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
            do {
                after = try save(target.id, in: change.vault, [path + "[delete]"], document: nil)
                try confirm(after, keeps: saved, except: saved.stagedFieldIDs)
            } catch let failure as Failure where hasOtherChanges {
                let done = change.password == .commit ? "新密码已经启用" : "其他修改已经保存"
                throw Failure(failure.kind, "\(done)，但待启用字段没有删掉：\(failure.message)", cause: failure.cause)
            }
            if after.hasStagedPassword { notes.append("待启用字段还留在条目里，请在 1Password 里手动删除。") }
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
