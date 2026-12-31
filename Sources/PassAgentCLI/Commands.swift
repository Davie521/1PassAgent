import Darwin
import Foundation
import PassAgentCore

struct Commands {
    let environment: Environment
    let directory: String

    private var unattendedParent: Bool { environment["ONEPASSAGENT_UNATTENDED"] == "1" }

    private static let taskOptions: Set<String> = ["task", "reason", "account"]
    private static let recipeOptions: Set<String> = ["length", "symbols"]
    private static let recipeFlags: Set<String> = ["no-symbols", "no-digits", "no-uppercase", "avoid-lookalikes"]

    // MARK: Output

    private func say(_ lines: [String], json: [String: Any], as arguments: Arguments) throws {
        if arguments.has("json") {
            let data = try JSONSerialization.data(
                withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            print(String(decoding: data, as: UTF8.self))
        } else {
            lines.forEach { print($0) }
        }
    }

    private static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    // MARK: Tasks

    /// Shown on the card so the user can tell which project is asking.
    private var project: String {
        guard let home = (try? homeDirectory(environment)).flatMap({ realpath($0, nil) }).map({ String(cString: $0) }),
              directory == home || directory.hasPrefix(home + "/") else { return directory }
        return "~" + directory.dropFirst(home.count)
    }

    /// For every command that needs the task process. A sandboxed one is refused before anything is recorded.
    private func store() throws -> TaskStore {
        guard !AgentSandbox.isActive else { throw AgentSandbox.failure }
        return try TaskStore(home: homeDirectory(environment))
    }

    /// The named task, or one made for this command alone.
    private func client(_ arguments: Arguments, scope: Scope, selectedSettings: Settings?) throws -> (client: TaskClient, reason: String?) {
        let store = try store()
        if let id = arguments["task"] ?? environment["ONEPASSAGENT_TASK"] {
            guard arguments["account"] == nil, !arguments.has("unattended"), arguments.all("retry-approved").isEmpty else {
                throw Failure(.usage, "账户、无人值守和重试许可在开始任务时确定，不能在中途更改。")
            }
            let record = try store.load(id)
            guard !record.isSingleUse, !unattendedParent || record.scope.unattended else {
                throw Failure(.scope, "不能加入单次任务，也不能在免交互环境使用个人任务。")
            }
            if (record.agentCount > 0 || record.scope.allowsOTP), arguments["reason"] != nil {
                throw Failure(.usage, "协作或动态验证码任务使用发起时的用途，不允许另写 --reason。")
            }
            guard scope.account == nil || scope.account == record.scope.account else {
                throw Failure(.scope, "项目配置要求账户“\(scope.account!)”，和任务使用的账户不同。")
            }
            return (TaskClient(store: store, record: record, environment: environment),
                    try arguments["reason"].map(Purpose.validate))
        }
        var scope = scope
        if unattendedParent {
            guard !scope.mayWrite, scope.account == nil, scope.discoverPersonal != true else {
                throw Failure(.scope, "嵌套免交互任务禁止写入及个人账户访问。")
            }
            scope.unattended = true
        }
        let record = try store.create(
            reason: Purpose.validate(arguments["reason"]), conversation: Conversation.identify(environment),
            scope: scope, isSingleUse: true, approvedRetries: arguments.all("retry-approved"), environment: environment,
            selectedSettings: selectedSettings)
        return (TaskClient(store: store, record: record, environment: environment), nil)
    }

    private func perform(_ job: Job, _ arguments: Arguments, scope: Scope, selectedSettings: Settings? = nil,
                         deliverInCaller: Bool = false) throws -> (reply: Reply, client: TaskClient) {
        try job.checkNames()
        let (client, reason) = try client(arguments, scope: scope, selectedSettings: selectedSettings)
        var handedOff = false
        defer { if client.record.isSingleUse && !handedOff { try? client.end() } }
        let reply = try client.perform(job, reason: reason, project: project)
        handedOff = deliverInCaller
        return (reply, client)
    }

    func task(_ raw: [String]) throws {
        switch raw.first {
        case "begin": try begin(Array(raw.dropFirst()))
        case "end", "stop":
            let arguments = try Arguments(Array(raw.dropFirst()), options: ["task"], flags: ["json"])
            let store = try store()
            let record = try store.load(arguments.required("task", "任务编号"))
            let client = TaskClient(store: store, record: record, environment: environment)
            if raw[0] == "end" {
                try client.end()
                try say(["任务已结束，许可随之失效。"], json: ["task": record.id, "state": "ended"], as: arguments)
            } else {
                let note = try client.stop()
                try say(["任务已停止，不会再访问 1Password。"],
                        json: ["task": record.id, "state": "stopped", "stop": note.id], as: arguments)
            }
        default:
            throw Failure(.usage, "请写 task begin、task end 或 task stop。")
        }
    }

    private func begin(_ raw: [String]) throws {
        let arguments = try Arguments(
            raw, options: ["reason", "account", "minutes", "item", "expected-username"], repeatable: ["vault", "site", "program", "retry-approved", "agent-thread"],
            flags: ["write", "unattended", "json", "allow-otp"])
        var scope = Scope(
            account: arguments["account"], vaults: arguments.all("vault"),
            sites: try arguments.all("site").map { try WebOrigin($0) },
            programs: try arguments.all("program").map {
                try ProgramRunner.locate($0, environment: environment, directory: directory)
            },
            mayWrite: arguments.has("write"), unattended: arguments.has("unattended") || unattendedParent)
        guard !scope.vaults.isEmpty else { throw Failure(.usage, "请用 --vault 写明可以访问的保险库。") }
        guard !scope.unattended || (!scope.mayWrite && scope.account == nil) else {
            throw Failure(.usage, "无人值守任务只能用服务账户读取。")
        }
        if arguments.has("allow-otp") {
            try scope.enableOTP(item: arguments.required("item", "登录条目"), username: arguments.required("expected-username", "预期账号"))
        } else if arguments["item"] != nil || arguments["expected-username"] != nil {
            throw Failure(.usage, "任务级条目和账号限制仅支持 --allow-otp。")
        }
        guard let minutes = Int(arguments["minutes"] ?? "120") else { throw Failure(.usage, "--minutes 要写整数。") }
        let record = try store().create(
            reason: Purpose.validate(arguments["reason"]), conversation: Conversation.identify(environment),
            scope: scope, minutes: minutes, approvedRetries: arguments.all("retry-approved"),
            agentThreads: arguments.all("agent-thread"), environment: environment)
        try say(["任务已开始：\(record.id)"] + describe(scope) + ["有效期至：\(Self.time(record.expiresAt))"],
                json: ["task": record.id, "expires": Self.time(record.expiresAt)], as: arguments)
    }

    private func describe(_ scope: Scope) -> [String] {
        var parts = ["保险库 " + scope.vaults.joined(separator: "、")]
        if !scope.sites.isEmpty { parts.append("网站 " + scope.sites.map(\.description).joined(separator: "、")) }
        if !scope.programs.isEmpty { parts.append("程序 " + scope.programs.joined(separator: "、")) }
        if scope.isWebsiteLogin { parts.append("按网站唯一匹配并提交，含一次动态验证码") }
        else if scope.allowsOTP { parts.append("指定登录条目及账号，含一次动态验证码") }
        parts.append(scope.mayWrite ? "可写入" : "只读")
        parts.append(scope.unattended ? "仅服务账户" : scope.account.map { "账户 \($0)" } ?? "默认账户")
        return ["许可范围：" + parts.joined(separator: "；")]
    }

    // MARK: exec

    func exec(_ raw: [String]) throws -> Int32 {
        let arguments = try Arguments(
            raw, options: Self.taskOptions.union(["config"]), repeatable: ["var", "env", "retry-approved"],
            flags: ["all", "unattended"], takesProgram: true)
        guard let name = arguments.program.first else { throw Failure(.usage, "请在 -- 后面写明要运行的程序。") }
        let path = try ProgramRunner.locate(name, environment: environment, directory: directory)

        var references: [String: SecretReference] = [:]
        for pair in arguments.all("env") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, references[parts[0]] == nil else { throw Failure(.usage, "--env 要写成 变量名=op://保险库/条目/字段，且不能重复。") }
            references[parts[0]] = try SecretReference(parts[1])
        }
        var account = arguments["account"]
        let names = arguments.all("var").flatMap { $0.split(separator: ",").map(String.init) }
        if !names.isEmpty || arguments.has("all") {
            let file = URL(fileURLWithPath: arguments["config"] ?? "fnox.toml", relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                throw Failure(.usage, "读不到项目配置 \(file.path)。")
            }
            let config = try ProjectConfig(toml: text)
            let selected = try config.select(arguments.has("all") ? config.names : names)
            guard Set(selected.references.keys).isDisjoint(with: references.keys) else { throw Failure(.usage, "同一个变量指定了两次。") }
            references.merge(selected.references) { first, _ in first }
            if let requested = account, let configured = selected.account, requested != configured {
                throw Failure(.scope, "指定账户和项目要求的账户不同，未读取。")
            }
            account = account ?? selected.account
        }
        guard !references.isEmpty else {
            throw Failure(.usage, "请写明需要哪些变量：--var 变量名 取自 fnox.toml，--env 变量名=op://… 直接指定，--all 取配置里的全部。")
        }
        try references.keys.forEach(ProgramRunner.checkVariable)

        let job = ValuesJob(references: references.sorted { $0.key < $1.key }.map(\.value), program: path)
        let (reply, client) = try perform(.values(job), arguments, scope: Scope(
            account: account, vaults: Set(references.values.map(\.vault)).sorted(), programs: [path],
            unattended: arguments.has("unattended")), deliverInCaller: true)
        var launched = false
        defer { if !launched && client.record.isSingleUse { try? client.end() } }
        guard case .values(let found) = reply else { throw Failure(.unavailable, "任务进程返回了意外的结果。") }
        let values = try references.mapValues { reference -> String in
            guard let value = found[reference.description], !value.contains("\0") else {
                throw Failure(.unavailable, "缺少字段“\(reference.field)”，没有启动程序。")
            }
            return value
        }
        // Commands started by the program join the same task and stop with it.
        var inherited = environment
        inherited["ONEPASSAGENT_TASK"] = client.record.isSingleUse ? nil : client.record.id
        let policy = try client.checkExecution(job)
        if policy.unattended { inherited["ONEPASSAGENT_UNATTENDED"] = "1" }
        return try ProgramRunner.run(path, name: name, arguments: Array(arguments.program.dropFirst()),
                                     environment: inherited, values: values, identity: policy.identity) {
            launched = true
            if client.record.isSingleUse { try? client.end() }
        }
    }

    /// Website-only discovery and submission is separate from ordinary non-submitting fill.
    func login(_ raw: [String]) throws {
        let args = try Arguments(raw, options: ["reason", "site", "session", "profile", "page", "account-selector"],
                                 repeatable: ["retry-approved"], flags: ["json", "unattended", "allow-otp", "submit"])
        guard environment["ONEPASSAGENT_TASK"] == nil, !unattendedParent,
              args.has("unattended"), args.has("allow-otp"), args.has("submit") else {
            throw Failure(.scope, "自动登录需要独立任务，以及 --unattended、--allow-otp 和 --submit 的明确许可。")
        }
        let settings = try Settings.load(store().settings)
        let request = try WebsiteLogin(vault: settings.loginVault(),
                                       site: WebOrigin(args.required("site", "登录网站")),
                                       session: args.required("session", "OpenCLI 会话"),
                                       profile: args.required("profile", "浏览器 contextId"),
                                       page: args["page"], accountSelector: args["account-selector"])
        let (reply, client) = try perform(.website(request), args, scope: Scope(website: request), selectedSettings: settings)
        guard case .signedIn = reply else { throw Failure(.page, "未能核实登录结果，请勿重复提交。") }
        let tally = try client.store.load(client.record.id).tally
        try say(["已匹配唯一条目，网站已登录且账号一致。"],
                json: ["state": "signed-in", "task": client.record.id, "lookups": tally.lookups,
                       "reads": tally.reads, "writes": tally.writes], as: args)
    }

    // MARK: fill

    private static let slotNames = ["otp": "动态验证码", "username": "用户名", "email": "邮箱", "password": "密码",
                                    "new-password": "新密码", "confirm-password": "确认密码"]

    func fill(_ raw: [String]) throws {
        let selectors = ["otp", "username", "email", "password", "new-password", "confirm-password"]
        let arguments = try Arguments(
            raw, options: Self.taskOptions.union(["expected-username", "session", "site", "vault", "item", "profile", "page", "form", "fields",
                                                  "account-selector", "account-text", "login-frame"]).union(selectors.map { $0 + "-selector" }),
            repeatable: ["retry-approved"], flags: ["check", "unattended", "json", "auto", "lookup-only", "aliyun-login-frame"])
        var request = LoginPage.Request(
            session: try arguments.required("session", "OpenCLI 会话名"), site: try WebOrigin(arguments.required("site", "目标网址")),
            slots: (arguments["fields"] ?? "username,password").split(separator: ",").map(String.init))
        guard let form = LoginPage.Form(rawValue: arguments["form"] ?? "login") else {
            throw Failure(.usage, "--form 只能是 login、signup 或 change。")
        }
        if form == .change, arguments["fields"] == nil { request.slots = [] }
        let allowed = form == .login ? ["username", "email", "password", "otp"] : ["username", "email", "password", "new-password", "confirm-password"]
        guard request.slots.allSatisfy(allowed.contains), form != .login || !request.slots.isEmpty else {
            throw Failure(.usage, "--fields 只能包含 \(allowed.joined(separator: "、"))。")
        }
        let otp = request.slots.contains("otp")
        guard Set(request.slots).count == request.slots.count,
              !otp || (request.slots == ["otp"] && !arguments.has("auto") && !arguments.has("lookup-only")),
              otp || arguments["otp-selector"] == nil else {
            throw Failure(.usage, "字段不能重复。动态验证码只能单独使用 --fields otp。")
        }
        if otp && !arguments.has("check") && arguments["task"] == nil {
            throw Failure(.scope, "动态验证码需要显式指定已获许可的 --task。")
        }
        request.form = form
        request.profile = arguments["profile"]
        request.page = arguments["page"]
        for slot in selectors { request.selectors[slot] = arguments[slot + "-selector"] }
        request.accountSelector = arguments["account-selector"]
        request.accountText = arguments["account-text"]
        request.expectedUsername = arguments["expected-username"] ?? (form == .login ? request.accountText : nil)
        var frameSite: WebOrigin?
        if arguments.has("aliyun-login-frame") {
            guard arguments["login-frame"] == nil else { throw Failure(.usage, "请只指定一个登录框来源。") }
            frameSite = try WebOrigin("https://passport.aliyun.com")
        } else if let address = arguments["login-frame"] {
            let origin = try WebOrigin(address)
            guard address == origin.description || address == origin.description + "/" else {
                throw Failure(.usage, "--login-frame 仅接受 HTTPS 来源，例如 https://login.example.com。")
            }
            frameSite = origin
        }
        if frameSite != nil && (arguments["task"] != nil || environment["ONEPASSAGENT_TASK"] != nil) {
            throw Failure(.scope, "嵌入登录按次核对两个来源，不能复用任务。")
        }
        guard (request.accountSelector == nil) == (request.accountText == nil) else {
            throw Failure(.usage, "--account-selector 和 --account-text 要一起写。")
        }
        if let text = request.accountText, text.allSatisfy(\.isWhitespace) {
            throw Failure(.usage, "--account-text 不能是空白。请写页面上显示的账号。")
        }

        func signedIn() throws {
            try say(["已登录指定账号，不需要凭据。没有访问 1Password。"], json: ["state": "signed-in", "reads": 0], as: arguments)
        }
        // A dedicated login has no discovery stage. Send only the user's request.
        // The broker verifies the active tab; a separate --check still never contacts it.
        var activeClient: TaskClient?
        var taskSettings: Settings?
        if !arguments.has("check"), let task = arguments["task"] ?? environment["ONEPASSAGENT_TASK"] {
            let store = try store()
            let record = try store.load(task)
            let client = TaskClient(store: store, record: record, environment: environment)
            taskSettings = try client.checkedSettings()
            activeClient = client
        }
        if activeClient?.record.scope.allowsOTP == true {
            guard arguments["task"] != nil, request.profile != nil, form == .login,
                  !arguments.has("auto"), !arguments.has("lookup-only") else {
                throw Failure(.scope, "动态验证码任务要求显式指定 --task、--profile 和登录条目。")
            }
            let fields = request.slots.compactMap(LoginField.init(rawValue:))
            var job = LoginJob(vault: try arguments.required("vault", "保险库"),
                               item: try arguments.required("item", "登录条目"), site: request.site,
                               page: request.page, fields: fields)
            job.expectedUsername = try arguments.required("expected-username", "预期账号")
            job.delivery = request
            let reply = try perform(.login(job), arguments, scope: Scope(vaults: [job.vault], sites: [job.site])).reply
            if case .signedIn = reply { return try signedIn() }
            guard case .done = reply else { throw Failure(.unavailable, "没有收到填写结果。") }
            let slots = request.slots.compactMap { Self.slotNames[$0] }.joined(separator: "、")
            return try say(["已填写\(slots)，工具未提交。请核对网站是否已自动提交。"],
                           json: ["state": "filled", "slots": request.slots, "submitted": false], as: arguments)
        }

        let page = LoginPage(browser: Browser(port: Toolset.installed(environment: environment).browserPort),
                             request: request, frameSite: frameSite)
        let visit: LoginPage.Visit
        let standing: LoginPage.Standing
        do {
            standing = try page.inspect(markForFill: frameSite == nil && !arguments.has("check") && !arguments.has("lookup-only"))
        } catch let failure as Failure {
            if failure.cause == .failed, let activeClient, !arguments.has("lookup-only"),
               !activeClient.record.isSingleUse, activeClient.record.scope.sites.contains(request.site) {
                throw try activeClient.failLogin(failure, job: nil)
            }
            throw failure
        }
        switch standing {
        case .signedIn: return try signedIn()
        case .challenge:
            guard arguments.has("check") else { throw Failure(.page, "页面仍需验证，未读取或填写。") }
            return try say(["页面仍需验证，尚未确认登录。没有访问 1Password。"],
                           json: ["state": "challenge", "reads": 0], as: arguments)
        case .needsLogin(let current): visit = current
        }
        let slots = visit.slots.map { Self.slotNames[$0] ?? $0 }.joined(separator: "、")
        let elsewhere = visit.sendsTo.map { ["注意：表单会提交到 \($0)。"] } ?? []
        if arguments.has("check") {
            return try say(["需要登录。找到的输入框：\(slots)。没有访问 1Password。"] + elsewhere,
                           json: ["state": "needs-login", "slots": visit.slots, "reads": 0, "sendsTo": visit.sendsTo ?? ""], as: arguments)
        }

        guard visit.sendsTo == nil else {
            throw Failure(.page, "表单提交目标与登录网站不同，未读取或填写。")
        }
        var searchVaults = arguments["vault"].map { [$0] } ?? []
        var selectedSettings: Settings?
        var unattended = arguments.has("unattended") || unattendedParent
        let lookupOnly = arguments.has("lookup-only")
        let automatic = arguments.has("auto") || lookupOnly
            || (unattended && searchVaults.isEmpty && arguments["item"] == nil)
        if automatic {
            guard form == .login, arguments["item"] == nil, visit.sendsTo == nil else {
                throw Failure(.usage, "自动匹配仅用于已核实的登录表单，不能同时指定条目。")
            }
            if searchVaults.isEmpty {
                if let activeClient, let taskSettings {
                    searchVaults = try taskSettings.loginSearch(in: activeClient.record.scope)
                } else {
                    guard arguments["account"] == nil else { throw Failure(.scope, "服务账户自动查找不能指定个人账户。") }
                    let settings = try Settings.load(store().settings)
                    guard let names = settings.loginVaults else {
                        throw Failure(.scope, "未配置自动查找库，请明确指定已授权的保险库。")
                    }
                    selectedSettings = settings
                    searchVaults = names
                    unattended = true
                }
            }
        }
        guard let vault = searchVaults.first else { throw Failure(.usage, "请用 --vault 写明保险库。") }
        let item = try automatic ? "按网址匹配登录" : arguments.required("item", "条目")
        var job = LoginJob(vault: vault, item: item, site: request.site, page: visit.page, fields: page.fields(for: visit))
        job.form = request.form
        job.automatic = automatic
        job.additionalVaults = Array(searchVaults.dropFirst())
        job.lookupOnly = lookupOnly
        job.frameBinding = visit.frameBinding
        job.expectedUsername = request.expectedUsername
        let (reply, client) = try perform(.login(job), arguments, scope: Scope(
            account: arguments["account"], vaults: job.searchVaults, sites: job.browserSites, unattended: unattended),
            selectedSettings: selectedSettings, deliverInCaller: frameSite == nil)
        defer { if frameSite == nil && client.record.isSingleUse { try? client.end() } }
        if case .matchCount(let matches) = reply, job.lookupOnly {
            let filtered = job.expectedUsername != nil
            let criteria = filtered ? "已按指定账号筛选，" : ""
            return try say(["已查询 \(job.searchVaults.count) 个授权库，\(criteria)匹配 \(matches) 条，未读取密码或填写。"],
                           json: ["state": "checked", "matches": matches, "vaultCount": job.searchVaults.count,
                                  "usernameFiltered": filtered, "reads": 0], as: arguments)
        }
        if frameSite != nil {
            guard case .done = reply else { throw Failure(.unavailable, "没有收到登录框填写结果。") }
            return try say(["已填写\(slots)，没有提交。"],
                           json: ["state": "filled", "slots": visit.slots, "submitted": false, "sendsTo": ""], as: arguments)
        }
        guard case .login(let values) = reply else { throw Failure(.unavailable, "任务进程返回了意外的结果。") }
        do {
            try page.fill(values, in: visit) { try client.checkDelivery(.login(job)) }
        } catch {
            let failure = error as? Failure ?? Failure(.page, "网页填写失败。")
            throw try client.failLogin(failure, job: job)
        }
        client.note("填写网页", target: request.site.description, outcome: "完成，未提交")
        try say(["已填写\(slots)，没有提交。"] + elsewhere,
                json: ["state": "filled", "slots": visit.slots, "submitted": false, "sendsTo": visit.sendsTo ?? ""], as: arguments)
    }

    // MARK: create and edit

    private func recipe(_ arguments: Arguments) throws -> PasswordRecipe {
        guard let length = Int(arguments["length"] ?? "24") else { throw Failure(.usage, "--length 要写整数。") }
        return try PasswordRecipe(
            length: length,
            symbols: arguments.has("no-symbols") ? "" : arguments["symbols"] ?? PasswordRecipe.defaultSymbols,
            digits: !arguments.has("no-digits"), uppercase: !arguments.has("no-uppercase"),
            avoidsLookalikes: arguments.has("avoid-lookalikes"))
    }

    private func secretFromInput() throws -> String {
        guard isatty(STDIN_FILENO) == 0 else { throw Failure(.usage, "--secret-stdin 只接受管道输入，不能手动键入。") }
        var data = FileHandle.standardInput.readData(ofLength: 65_537)
        if data.last == 10 { data.removeLast() }
        guard !data.isEmpty, data.count <= 65_536, let text = String(data: data, encoding: .utf8) else {
            throw Failure(.usage, "标准输入是空的、太长或不是文本。")
        }
        return text
    }

    private func report(_ receipt: Receipt, _ what: String, _ arguments: Arguments) throws {
        let version = receipt.version.map { "，版本 \($0)" } ?? ""
        try say(["\(what)：\(receipt.title)（编号 \(receipt.itemID)\(version)）。"] + receipt.notes,
                json: ["item": receipt.itemID, "title": receipt.title, "version": receipt.version ?? 0, "notes": receipt.notes], as: arguments)
    }

    func create(_ raw: [String]) throws {
        let arguments = try Arguments(
            raw, options: Self.taskOptions.union(Self.recipeOptions).union(["vault", "title", "url", "username", "hostname"]),
            repeatable: ["retry-approved"],
            flags: Self.recipeFlags.union(["generate-password", "secret-stdin", "allow-duplicate", "json"]), words: 1)
        guard let kind = arguments.words.first.flatMap(NewItem.Kind.init) else {
            throw Failure(.usage, "请写 create login 或 create api。")
        }
        var item = NewItem(kind: kind, vault: try arguments.required("vault", "保险库"), title: try arguments.required("title", "条目名称"))
        item.url = arguments["url"]
        if let url = item.url { _ = try WebOrigin(url) }
        item.username = arguments["username"]
        item.hostname = arguments["hostname"]
        item.allowsDuplicate = arguments.has("allow-duplicate")
        guard arguments.has("generate-password") != arguments.has("secret-stdin") else {
            throw Failure(.usage, "请选一种：--generate-password 在本机生成，或 --secret-stdin 从管道读取。")
        }
        if arguments.has("secret-stdin") { item.secret = try secretFromInput() } else { item.recipe = try recipe(arguments) }
        let scope = Scope(account: arguments["account"], vaults: [item.vault], mayWrite: true)
        guard case .written(let receipt) = try perform(.create(item), arguments, scope: scope).reply else { throw Failure(.uncertain, "写入结果未知。") }
        try report(receipt, "已新建", arguments)
    }

    func edit(_ raw: [String]) throws {
        let steps: [String: PasswordStep] = [
            "replace-password": .replace, "stage-password": .stage, "commit-password": .commit, "discard-password": .discard,
        ]
        let arguments = try Arguments(
            raw, options: Self.taskOptions.union(Self.recipeOptions).union(["vault", "item", "title", "url", "username", "section", "secret-field"]),
            repeatable: ["field", "retry-approved"],
            flags: Self.recipeFlags.union(steps.keys).union(["secret-stdin", "new-field", "no-passkey", "json"]))
        var change = ItemEdit(vault: try arguments.required("vault", "保险库"), item: try arguments.required("item", "条目名称或编号"))
        change.title = arguments["title"]
        change.url = arguments["url"]
        if let url = change.url { _ = try WebOrigin(url) }
        change.username = arguments["username"]
        change.section = arguments["section"]
        change.allowsNewFields = arguments.has("new-field")
        change.hasNoPasskey = arguments.has("no-passkey")
        for pair in arguments.all("field") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty else { throw Failure(.usage, "--field 要写成 名称=值。") }
            let hidden = ["otp", "验证码", "password", "passwd", "secret", "token", "credential", "api key", "apikey", "密码", "口令", "密钥", "令牌"]
            guard !hidden.contains(where: { parts[0].localizedCaseInsensitiveContains($0) }) else {
                throw Failure(.usage, "“\(parts[0])”像是隐藏字段。请用 --secret-field 指定名称，再用 --secret-stdin 从管道传值。")
            }
            change.texts.append(FieldEdit(name: parts[0], value: parts[1]))
        }
        guard (arguments["secret-field"] != nil) == arguments.has("secret-stdin") else {
            throw Failure(.usage, "--secret-field 和 --secret-stdin 要一起写。")
        }
        if let name = arguments["secret-field"] {
            change.secrets = [FieldEdit(name: name, value: try secretFromInput())]
        }
        let chosen = steps.filter { arguments.has($0.key) }
        guard chosen.count <= 1 else { throw Failure(.usage, "一次只能做一种密码操作。") }
        change.password = chosen.first?.value
        if change.password == .replace || change.password == .stage { change.recipe = try recipe(arguments) }
        guard change.password != nil || change.title != nil || change.url != nil || change.username != nil
                || !change.texts.isEmpty || !change.secrets.isEmpty else {
            throw Failure(.usage, "请写明要修改什么。")
        }
        let scope = Scope(account: arguments["account"], vaults: [change.vault], mayWrite: true)
        guard case .written(let receipt) = try perform(.edit(change), arguments, scope: scope).reply else { throw Failure(.uncertain, "写入结果未知。") }
        try report(receipt, change.password.map(Self.done) ?? "已修改", arguments)
    }

    private static func done(_ step: PasswordStep) -> String {
        switch step {
        case .replace: return "已更新保险库里的密码，网站上的密码没有变"
        case .stage: return "新密码已生成并保存为待启用"
        case .commit: return "新密码已启用"
        case .discard: return "已放弃待启用的新密码"
        }
    }

    // MARK: status and doctor

    func status(_ raw: [String]) throws {
        let arguments = try Arguments(raw, options: ["task"], flags: ["json", "all"])
        let store = try TaskStore(home: homeDirectory(environment)), conversation = Conversation.identify(environment)
        let records: [TaskRecord]
        if let id = arguments["task"] ?? environment["ONEPASSAGENT_TASK"] {
            records = [try store.load(id)]
        } else {
            records = Array(store.recent().filter { arguments.has("all") || $0.includes(conversation) }.prefix(10))
        }
        guard !records.isEmpty else { return try say(["这个对话里没有任务。"], json: ["tasks": []], as: arguments) }
        try say(records.map { describe($0).joined(separator: "\n") + "\n" }, json: ["tasks": records.map(summary)], as: arguments)
    }

    private func state(_ record: TaskRecord) -> String {
        switch record.state {
        case .active: return record.isExpired ? "已过期" : "进行中"
        case .ended: return "已结束"
        case .stopped: return "已停止"
        }
    }

    private func describe(_ record: TaskRecord) -> [String] {
        let tally = record.tally
        var lines = ["任务 \(record.id)：\(state(record))", "用途：\(record.reason)"] + describe(record.scope)
        if record.agentCount > 0 { lines.append("协作：发起者和另外 \(record.agentCount) 个对话共用本任务的只读终端") }
        lines.append("有效期至：\(Self.time(record.expiresAt))")
        lines.append("字段需求 \(tally.fieldsAsked) 个；同次合并 \(tally.fieldsMerged) 个；并发合并 \(tally.requestsMerged) 次")
        lines.append("调用 1Password CLI：读取 \(tally.reads) 次，查目录 \(tally.lookups) 次，写入 \(tally.writes) 次")
        lines.append("授权弹窗：确认属于本任务 \(tally.promptsSeen) 次；归属不明 \(tally.promptsUnclear) 次；没看到的不计入")
        if let requests = tally.biometricRequests { lines.append("旧版本本机指纹请求：\(requests) 次") }
        lines += record.steps.map { "  \(Self.time($0.at))  \($0.action) → \($0.target)：\($0.outcome)" }
        if let stop = record.stop { lines.append("停在“\(stop.step)”：\(stop.cause.label)。\(stop.message)（编号 \(stop.id)）") }
        return lines
    }

    private func summary(_ record: TaskRecord) -> [String: Any] {
        let tally = record.tally
        var result: [String: Any] = [
            "task": record.id, "state": record.state == .active && record.isExpired ? "expired" : record.state.rawValue,
            "reason": record.reason, "expires": Self.time(record.expiresAt),
            "allowsOTP": record.scope.allowsOTP, "agentCount": record.agentCount, "fieldsAsked": tally.fieldsAsked, "fieldsMerged": tally.fieldsMerged, "requestsMerged": tally.requestsMerged,
            "reads": tally.reads, "lookups": tally.lookups, "writes": tally.writes,
            "biometricRequests": tally.biometricRequests ?? 0,
            "promptsSeen": tally.promptsSeen, "promptsUnclear": tally.promptsUnclear,
            "steps": record.steps.map { ["at": Self.time($0.at), "action": $0.action, "target": $0.target, "outcome": $0.outcome] },
        ]
        if let stop = record.stop {
            result["stop"] = ["id": stop.id, "cause": stop.cause.rawValue, "step": stop.step, "message": stop.message]
        }
        return result
    }

    func linkAccount(_ raw: [String]) throws {
        guard !unattendedParent else { throw Failure(.scope, "免交互环境禁止读取个人账户信息。") }
        let args = try Arguments(raw, flags: ["json"])
        guard args.has("json"), isatty(STDOUT_FILENO) == 0 else { throw Failure(.usage, "账户定位信息仅供本机管道使用。") }
        let meta = try LinkMetadata.localAccount(environment)
        try say([], json: meta, as: args)
    }

    func audit(_ raw: [String]) throws {
        let args = try Arguments(raw, options: ["reason"], repeatable: ["vault", "retry-approved"], flags: ["unattended", "json", "link-index"])
        guard environment["ONEPASSAGENT_TASK"] == nil else { throw Failure(.scope, "目录盘点需要独立的只读任务。") }
        let names = args.all("vault")
        var scope = Scope(vaults: names, unattended: args.has("unattended"))
        scope.auditOnly = true
        if args.has("link-index") {
            guard args.has("json"), scope.unattended, isatty(STDOUT_FILENO) == 0 else {
                throw Failure(.scope, "条目定位仅支持免交互目录和本机管道。")
            }
            scope.linkIndex = true
        }
        let (reply, _) = try perform(.audit(names), args, scope: scope)
        guard case .audit(let rows) = reply else { throw Failure(.unavailable, "没有收到盘点结果。") }
        try say(["盘点完成，共 \(rows.count) 项。使用 --json 获取脱敏分类。"], json: ["items": rows], as: args)
    }

    func vaultInfo(_ raw: [String]) throws {
        let arguments = try Arguments(raw, options: ["reason"], repeatable: ["vault", "retry-approved"], flags: ["unattended", "json"])
        guard arguments.has("unattended"), environment["ONEPASSAGENT_TASK"] == nil else {
            throw Failure(.scope, "库名核对必须单独使用 --unattended。")
        }
        let ids = arguments.all("vault")
        let (reply, _) = try perform(.vaultInfo(ids), arguments, scope: Scope(vaults: ids, unattended: true))
        guard case .vaultNames(let names) = reply else { throw Failure(.unavailable, "没有返回库名。") }
        try say(names, json: ["names": names], as: arguments)
    }

    func doctor(_ raw: [String]) throws -> Int32 {
        let arguments = try Arguments(raw, flags: ["json"])
        let checks = Doctor.run(environment: environment)
        let marks: [Doctor.Result: String] = [.ok: "正常", .optional: "可选", .failed: "有问题"]
        try say(checks.map { "[\(marks[$0.result]!)] \($0.name)：\($0.detail)" }
                    + ["以上只检查本机，没有访问 1Password。"],
                json: ["checks": checks.map { ["name": $0.name, "result": $0.result.rawValue, "detail": $0.detail] }], as: arguments)
        return checks.contains { $0.result == .failed } ? 1 : 0
    }
}
