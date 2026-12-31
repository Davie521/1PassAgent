import XCTest
@testable import PassAgentCore

/// Twenty cases for the twelve acceptance criteria. Each one runs the real command-line tool.
/// See docs/evaluation.md for the mapping.
final class AcceptanceTests: XCTestCase {
    private let token = "op://Development/Deploy API/credential"
    private let user = "op://Development/Deploy API/username"
    private let staging = "op://Development/Deploy API/staging/token"

    private func exec(_ task: String, _ pairs: String..., program: [String] = ["/usr/bin/true"]) -> [String] {
        ["exec", "--task", task] + pairs.flatMap { ["--env", $0] } + ["--"] + program
    }

    private func fill(_ extra: String..., site: String = "https://shop.example.com", item: String = "订单后台") -> [String] {
        ["fill", "--reason", "登录订单后台，用于查询未发货订单", "--session", "shop", "--site", site,
         "--vault", "工作", "--item", item] + extra
    }

    private func browser(_ box: Sandbox, _ page: String, at address: String = "https://shop.example.com/login") -> FakeBrowser {
        let browser = FakeBrowser()
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        browser.load(page, at: address)
        return browser
    }

    // MARK: 1. Already signed in

    func test01_已登录正确账号时零次访问() throws {
        let box = try Sandbox(), browser = browser(box, Pages.signedIn, at: "https://shop.example.com/orders")
        let result = try box.start(fill("--account-selector", ".who", "--account-text", "ops@example.com")).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertTrue(result.output.contains("不需要凭据"))
        XCTAssertEqual(box.calls.count, 0)
        XCTAssertEqual(browser.scripts.count, 1, "只检查页面，不填写")
    }

    func test02_查询筛选翻页过程中零次访问() throws {
        let box = try Sandbox(), browser = browser(box, Pages.signedIn, at: "https://shop.example.com/orders")
        for address in ["orders?state=unshipped", "orders?state=unshipped&page=2", "orders/export"] {
            browser.load(Pages.signedIn, at: "https://shop.example.com/" + address)
            let result = try box.start(["fill", "--session", "shop", "--site", "https://shop.example.com", "--check",
                                        "--account-selector", ".who", "--account-text", "ops@example.com"]).finish()
            XCTAssertEqual(result.status, 0, result.errors)
        }
        XCTAssertEqual(box.calls.count, 0)
        XCTAssertTrue(box.records.isEmpty, "没有因为检查页面而建立任务")
    }

    // MARK: 2. One read per fill, never submitted

    func test03_填写用户名和密码只读一次且不提交() throws {
        let box = try Sandbox(), browser = browser(box, Pages.login)
        let result = try box.start(fill()).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(browser.read("document.querySelector('#user').value"), "ops@example.com")
        XCTAssertEqual(browser.read("document.querySelector('#pass').value"), "shop-pass-7Kq2")
        XCTAssertEqual(browser.read("window.submits"), "0")
        XCTAssertEqual(box.calls.map(\.arguments), [["item", "get", "订单后台", "--vault", "工作", "--format", "json"]])
        XCTAssertEqual(box.records.first?.tally.fieldsAsked, 2)
        XCTAssertEqual(box.records.first?.tally.reads, 1)
    }

    // MARK: 3. Nothing is delivered on a mismatch

    func test04_协议主机端口不符时不读取() throws {
        let box = try Sandbox(), browser = browser(box, Pages.login)
        for address in ["https://shop.example.com.evil.test/login", "https://example.com/login", "https://login.shop.example.com/",
                        "https://shop.example.com:8443/login", "http://shop.example.com/login"] {
            browser.load(Pages.login, at: address)
            let result = try box.start(fill()).finish()
            XCTAssertEqual(result.status, 65, address)
            XCTAssertEqual(browser.read("document.querySelector('#pass').value"), "")
        }
        XCTAssertEqual(try box.start(fill(site: "http://shop.example.com")).finish().status, 64, "不向 http 网站填写")
        XCTAssertEqual(box.calls.count, 0)
    }

    func test05_账号不符或身份不明时不读取() throws {
        let box = try Sandbox(), browser = browser(box, Pages.signedIn)
        let check = ["--account-selector", ".who", "--account-text"]
        for (page, text) in [(Pages.signedIn, "boss@example.com"), (Pages.signedIn, "s@example.com"),
                             ("<span class=who>wangops@example.com</span>", "ops@example.com"), ("<h1>加载中</h1>", "ops@example.com")] {
            browser.load(page)
            let result = try box.start(fill() + check + [text]).finish()
            XCTAssertEqual(result.status, 65, "\(text)：\(result.text)")
        }
        XCTAssertEqual(box.calls.count, 0)
    }

    func test06_填写前页面跳转或换标签页时不交付() throws {
        let box = try Sandbox(), browser = browser(box, Pages.login)
        browser.beforeScript = { if $0 == 1 { browser.navigate("history.pushState({}, '', '/login?next=other')") } }
        let moved = try box.start(fill()).finish()
        XCTAssertEqual(moved.status, 65, moved.text)
        XCTAssertEqual(browser.read("document.querySelector('#pass').value"), "")
        let stopped = try XCTUnwrap(box.records.first?.stop)
        XCTAssertEqual(stopped.cause, .failed)
        XCTAssertEqual(try box.start(fill()).finish().status, 77)
        XCTAssertEqual(box.calls.count, 1)

        browser.load(Pages.login)
        let seen = browser.scripts.count
        browser.beforeScript = { if $0 == seen + 1 { browser.tab = "tab-2" } }
        let switched = try box.start(fill("--retry-approved", stopped.id)).finish()
        XCTAssertEqual(switched.status, 65, switched.text)
        XCTAssertEqual(browser.read("document.querySelector('#pass').value"), "")
        XCTAssertEqual(box.calls.count, 2, "每次填写各读一次，没有重试")
    }

    func test07_密码框变成明文时清空并停止() throws {
        let box = try Sandbox()
        let revealing = Pages.login.replacingOccurrences(of: "type=\"password\"", with: "type=\"password\" oninput=\"this.type='text'\"")
        let browser = browser(box, revealing)
        XCTAssertEqual(try box.start(fill()).finish().status, 65)
        XCTAssertEqual(browser.read("document.querySelector('#pass').value"), "")
        XCTAssertEqual(browser.read("document.querySelector('#user').value"), "")

        browser.load(Pages.login.replacingOccurrences(of: "type=\"password\"", with: "type=\"text\""))
        let calls = box.calls.count
        XCTAssertEqual(try box.start(fill("--password-selector", "#pass")).finish().status, 65)
        XCTAssertEqual(box.calls.count, calls, "一开始就不是密码框时不读取")
    }

    func test08_条目没有登记这个网址时不交付() throws {
        let box = try Sandbox(), browser = browser(box, Pages.login, at: "https://twin.example.com/login")
        let result = try box.start(fill(site: "https://twin.example.com")).finish()
        XCTAssertEqual(result.status, 65, result.text)
        XCTAssertTrue(result.errors.contains("没有登记"))
        XCTAssertEqual(browser.scripts.count, 1, "没有向页面发送填写脚本")
        XCTAssertEqual(browser.read("document.querySelector('#pass').value"), "")
    }

    // MARK: 4. One read per field, only the chosen ones

    func test09_两个变量引用同一字段只读一次() throws {
        let box = try Sandbox()
        try """
        [providers.team]
        type = "1password"
        vault = "Development"
        [secrets]
        FIRST = { provider = "team", value = "Deploy API/credential" }
        SECOND = { provider = "team", value = "op://Development/Deploy API/credential" }
        UNUSED = { provider = "team", value = "Database/password" }
        """.write(to: box.home.appendingPathComponent("fnox.toml"), atomically: true, encoding: .utf8)
        let script = #"[ "$FIRST" = "$SECOND" ] && [ ${#FIRST} -eq 19 ] && [ -z "$UNUSED" ] && echo "令牌是 $FIRST""#
        let result = try box.run("exec", "--reason", "读取部署令牌，用于检查测试环境", "--var", "FIRST,SECOND", "--", "/bin/sh", "-c", script)
        XCTAssertEqual(result.status, 0, result.text)
        XCTAssertEqual(result.output, "令牌是 [已隐藏]\n", "程序拿到了值，输出里看不到")
        XCTAssertEqual(box.calls.map(\.arguments), [["item", "get", "Deploy API", "--vault", "Development", "--format", "json"]])
        XCTAssertTrue(box.calls.allSatisfy { $0.references.isEmpty }, "按条目检查字段类型，不能把验证码当作普通变量")
        XCTAssertEqual(box.records.first?.tally.fieldsAsked, 2)
        XCTAssertEqual(box.records.first?.tally.fieldsMerged, 1)
    }

    // MARK: 5. Identical concurrent requests

    func test10_十个相同并发请求只读一次() throws {
        let box = try Sandbox()
        try box.set("plan", "hold-allow")
        let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        let commands = try (0..<10).map { _ in try box.start(exec(task, "TOKEN=" + token)) }
        try box.wait("九个请求加入同一次读取") { try box.record(task).tally.requestsMerged == 9 }
        try box.set("release", "")
        for command in commands { XCTAssertEqual(command.finish().status, 0) }
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(try box.record(task).tally.fieldsAsked, 10)
        XCTAssertEqual(box.cards.count, 1)
    }

    // MARK: 6. A refusal stops everything

    func test11_拒绝后队列和后续命令都不再取密() throws {
        let box = try Sandbox()
        try box.set("plan", "hold-deny allow")
        let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        let first = try box.start(exec(task, "TOKEN=" + token))
        box.wait("第一次读取开始") { box.calls.count == 1 }
        let waiting = [try box.start(exec(task, "NAME=" + user)), try box.start(exec(task, "OTHER=" + staging))]
        try box.wait("另外两个请求排队") { try box.record(task).tally.fieldsAsked == 3 }
        try box.set("release", "")
        for command in [first] + waiting {
            let result = command.finish()
            XCTAssertEqual(result.status, 77, result.text)
            XCTAssertTrue(result.errors.contains("--retry-approved"))
        }
        XCTAssertEqual(try box.start(exec(task, "NAME=" + user)).finish().status, 77)
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(try box.record(task).stop?.cause, .denied)
        box.wait("任务进程退出") { box.brokers(task).isEmpty }
    }

    func test12_拒绝后不能靠另建任务重试() throws {
        let box = try Sandbox()
        try box.set("plan", "deny allow")
        func attempt(_ extra: [String] = [], chat: String? = nil) throws -> Sandbox.Result {
            try box.start(["exec", "--reason", "读取部署令牌，用于检查测试环境", "--env", "TOKEN=" + token] + extra + ["--", "/usr/bin/true"], chat: chat).finish()
        }
        XCTAssertEqual(try attempt().status, 77)
        for extra in [[], ["--account", "另一个账户"], ["--unattended"]] { XCTAssertEqual(try attempt(extra).status, 77, "\(extra)") }
        let again = try box.run("task", "begin", "--reason", "换个说法再读一次令牌", "--vault", "Robots")
        XCTAssertEqual(again.status, 77)
        XCTAssertEqual(box.calls.count, 1, "没有再次访问 1Password")

        XCTAssertEqual(try attempt(chat: "chat-b").status, 0, "其他对话不受影响")
        let stop = try XCTUnwrap(box.records.compactMap(\.stop).first?.id)
        XCTAssertEqual(try attempt(["--retry-approved", stop]).status, 0, "用户同意后可以继续")
        XCTAssertEqual(box.calls.count, 3)
    }

    // MARK: 7. Tasks and chats stay apart

    func test13_不同任务和对话不共用读取与终端() throws {
        let box = try Sandbox()
        try box.set("plan", "hold-allow")
        let scope = ["--vault", "Development", "--program", "/usr/bin/true"]
        let first = try box.begin(scope[0], scope[1], scope[2], scope[3])
        let second = try box.begin(scope[0], scope[1], scope[2], scope[3], chat: "chat-b")
        let commands = [try box.start(exec(first, "TOKEN=" + token)), try box.start(exec(second, "TOKEN=" + token), chat: "chat-b")]
        box.wait("两个任务各自读取") { box.calls.count == 2 }
        XCTAssertEqual(try box.start(exec(first, "TOKEN=" + token), chat: "chat-b").finish().status, 76, "不能使用另一个对话的任务")
        try box.set("release", "")
        for command in commands { XCTAssertEqual(command.finish().status, 0) }
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(Set(box.calls.map(\.terminal)).count, 2, "各用各的终端")
        XCTAssertEqual(Set(box.calls.map(\.session)).count, 2)
        XCTAssertFalse(box.calls.contains { $0.terminal == "none" })

        XCTAssertEqual(try box.run("task", "end", "--task", first).status, 0)
        box.wait("任务结束后没有残留进程") { box.brokers(first).isEmpty }
        XCTAssertEqual(try box.start(exec(first, "TOKEN=" + token)).finish().status, 76, "结束后许可失效")
        XCTAssertEqual(box.calls.count, 2)
    }

    func test14_交付目标不同时不合并且范围外拒绝() throws {
        let box = try Sandbox()
        try box.set("plan", "hold-allow")
        let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true", "--program", "/bin/echo")
        let commands = [try box.start(exec(task, "TOKEN=" + token)), try box.start(exec(task, "TOKEN=" + token, program: ["/bin/echo"]))]
        try box.wait("两个请求都已提出") { try box.record(task).tally.fieldsAsked == 2 }
        try box.set("release", "")
        for command in commands { XCTAssertEqual(command.finish().status, 0) }
        XCTAssertEqual(box.calls.count, 2)

        for denied in [exec(task, "TOKEN=" + token, program: ["/bin/ls"]), exec(task, "TOKEN=op://Robots/CI/credential"),
                       ["create", "login", "--task", task, "--vault", "Development", "--title", "新条目", "--generate-password"]] {
            XCTAssertEqual(try box.start(denied).finish().status, 76, "\(denied)")
        }
        XCTAssertEqual(box.calls.count, 2, "超出许可时没有访问 1Password")
        XCTAssertEqual(try box.record(task).state, .active, "超出范围不影响原任务")
    }

    // MARK: 8. Unattended

    func test15_无人值守从不访问个人账户() throws {
        let box = try Sandbox()
        func attempt(_ reference: String) throws -> Sandbox.Result {
            try box.run("exec", "--reason", "读取机器人凭据，用于夜间检查", "--unattended", "--env", "TOKEN=" + reference, "--", "/usr/bin/true")
        }
        XCTAssertEqual(try attempt("op://Robots/CI/credential").status, 76, "没有配置服务账户")
        try box.useServiceAccount("ci", vaults: ["Robots"])
        XCTAssertEqual(try attempt(token).status, 76, "保险库没有匹配")
        XCTAssertEqual(box.calls.count, 0)

        XCTAssertEqual(try attempt("op://Robots/CI/credential").status, 0)
        XCTAssertEqual(box.calls.map(\.service), ["ci"])
        XCTAssertTrue(box.cards.isEmpty, "服务账户读取时保持静默")

        try box.set("service-plan", "fail")
        let failed = try attempt("op://Robots/CI/credential")
        XCTAssertEqual(failed.status, 69, failed.text)
        XCTAssertTrue(failed.errors.contains("没有改用个人账户"))
        XCTAssertTrue(box.calls.allSatisfy { $0.service == "ci" }, "个人账户请求为零")
    }

    // MARK: 9. Purpose card

    func test16_用途卡先就绪且不含敏感值() throws {
        let box = try Sandbox()
        try box.set("card", "broken")
        let run = ["exec", "--reason", "读取部署令牌，用于检查测试环境", "--env", "TOKEN=" + token, "--", "/usr/bin/true"]
        XCTAssertEqual(try box.start(run).finish().status, 69)
        XCTAssertEqual(box.calls.count, 0, "卡片没有就绪就不读取")

        for (mode, seen, unclear) in [("prompt", 1, 0), ("unclear", 0, 1), ("ready", 0, 0)] {
            try box.set("card", mode)
            XCTAssertEqual(try box.start(run).finish().status, 0)
            XCTAssertEqual(box.records.first?.tally.promptsSeen, seen)
            XCTAssertEqual(box.records.first?.tally.promptsUnclear, unclear)
        }
        XCTAssertEqual(box.cards.last, [
            "reason": "读取部署令牌，用于检查测试环境", "action": "读取字段", "project": "~",
            "vault": "Development", "item": "Deploy API", "target": "true",
        ])
    }

    // MARK: 10. Writing

    func test17_新建条目时本机生成密码且不覆盖() throws {
        let box = try Sandbox()
        let create = ["create", "login", "--reason", "新建供应商登录，用于首次注册", "--vault", "工作", "--title", "供应商",
                      "--url", "https://supplier.example.com", "--username", "ops@example.com", "--generate-password", "--length", "20", "--no-symbols"]
        let result = try box.start(create).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        let password = try XCTUnwrap(box.value("password", of: "供应商"))
        XCTAssertEqual(password.count, 20)
        XCTAssertTrue(password.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
        XCTAssertFalse(result.text.contains(password))

        let count = box.vault.count
        let again = try box.start(create).finish()
        XCTAssertEqual(again.status, 73, again.text)
        XCTAssertEqual(box.vault.count, count, "没有重复新建")
        XCTAssertEqual(box.value("password", of: "供应商"), password, "没有覆盖")

        let stored = try box.run("create", "api", "--reason", "保存接口密钥，用于部署", "--vault", "Development", "--title", "支付接口",
                                 "--secret-stdin", input: "sk-live-0011223344\n")
        XCTAssertEqual(stored.status, 0, stored.errors)
        XCTAssertEqual(box.value("credential", of: "支付接口"), "sk-live-0011223344")
    }

    func test18_编辑保留其他字段且改密部分失败有准确结果() throws {
        let box = try Sandbox()
        func edit(_ options: String..., item: String = "订单后台") throws -> Sandbox.Result {
            try box.start(["edit", "--reason", "更换订单后台密码，用于例行轮换", "--vault", "工作", "--item", item] + options).finish()
        }
        XCTAssertEqual(try edit("--username", "new@example.com", item: "同名").status, 73, "同名时不猜测")
        XCTAssertEqual(try edit("--stage-password").status, 76, "没有确认通行密钥")
        XCTAssertEqual(box.calls.filter { $0.arguments.prefix(2) == ["item", "edit"] }.count, 0)

        XCTAssertEqual(try edit("--username", "new@example.com", item: "有通行密钥").status, 0)
        XCTAssertEqual(box.item("有通行密钥")["passkey"] as? Bool, true, "普通字段的修改保留通行密钥")

        let staged = try edit("--stage-password", "--no-passkey")
        XCTAssertEqual(staged.status, 0, staged.errors)
        let pending = try XCTUnwrap(box.value("pending-password", of: "订单后台"))
        XCTAssertEqual(box.value("password", of: "订单后台"), "shop-pass-7Kq2", "网站确认前主密码不变")

        // The website accepted the new password, but saving it as the main one fails.
        let before = box.calls.count
        try box.set("plan", Array(repeating: "allow", count: before + 2).joined(separator: " ") + " fail allow")
        let failed = try edit("--commit-password", "--no-passkey")
        XCTAssertEqual(failed.status, 69, failed.text)
        XCTAssertEqual(box.records.first?.stop?.step, "启用新密码", "说明是哪一步失败")
        XCTAssertEqual(box.value("pending-password", of: "订单后台"), pending, "新密码没有丢")
        XCTAssertEqual(try edit("--commit-password", "--no-passkey").status, 77, "不自动重试")
        XCTAssertEqual(box.calls.count, before + 3)

        let stop = try XCTUnwrap(box.records.compactMap(\.stop).first?.id)
        let committed = try edit("--commit-password", "--no-passkey", "--retry-approved", stop)
        XCTAssertEqual(committed.status, 0, committed.errors)
        XCTAssertEqual(box.value("password", of: "订单后台"), pending)
        XCTAssertNil(box.value("pending-password", of: "订单后台"))
        XCTAssertEqual(box.value("恢复码", of: "订单后台"), "recovery-4411-7788")
        XCTAssertEqual(box.value("notesPlain", of: "订单后台"), "仓库后台，周一更换")
    }

    // MARK: 11. Authorization expires, the task goes on

    func test19_取密授权过期后任务仍可继续() throws {
        let box = try Sandbox(), browser = browser(box, Pages.signedIn, at: "https://shop.example.com/orders")
        box.environment["ONEPASSAGENT_TEST_IDLE_LIMIT"] = "0.2"
        let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true", "--site", "https://shop.example.com")
        XCTAssertEqual(try box.start(exec(task, "TOKEN=" + token)).finish().status, 0)
        box.wait("空闲后任务进程退出") { box.brokers(task).isEmpty }

        XCTAssertEqual(try box.record(task).state, .active)
        let look = try box.run("fill", "--task", task, "--session", "shop", "--site", "https://shop.example.com",
                               "--account-selector", ".who", "--account-text", "ops@example.com")
        XCTAssertEqual(look.status, 0, look.errors)
        XCTAssertEqual(box.calls.count, 1, "网站仍登录时继续工作，不取密")
        XCTAssertEqual(browser.scripts.count, 1)

        XCTAssertEqual(try box.start(exec(task, "TOKEN=" + token)).finish().status, 0)
        XCTAssertEqual(box.calls.count, 2, "旧值没有缓存，重新读取")
        XCTAssertEqual(Set(box.calls.map(\.session)).count, 2, "新的终端，由 1Password 重新验证")
    }

    // MARK: 12. Installation

    func test20_安装升级诊断回退不破坏现有环境() throws {
        let box = try Sandbox()
        let files = FileManager.default, bin = box.home.appendingPathComponent(".local/bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["op-why", "fnox-why", "opencli-fill"] { try "原有工具 \(name)".write(to: bin.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        func install(_ options: String...) throws -> (status: Int32, text: String) {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [source.appendingPathComponent("scripts/install.sh").path] + options
            process.environment = ["HOME": box.home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "zh_CN.UTF-8"]
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return (process.terminationStatus, text)
        }
        func version() throws -> String {
            let process = Process(), output = Pipe()
            process.executableURL = bin.appendingPathComponent("1passagent")
            process.arguments = ["--version"]
            process.standardOutput = output
            try process.run()
            process.waitUntilExit()
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .newlines)
        }

        let old = box.home.appendingPathComponent("old")
        try files.createDirectory(at: old, withIntermediateDirectories: true)
        for name in ["1passagent", "1passagent-card", "1passagent-keychain"] {
            try "#!/bin/sh\necho '1passagent 0.0.9'\n".write(to: old.appendingPathComponent(name), atomically: true, encoding: .utf8)
            chmod(old.appendingPathComponent(name).path, 0o755)
        }
        let first = try install("--from", old.path)
        XCTAssertEqual(first.status, 0, first.text)
        XCTAssertEqual(try version(), "1passagent 0.0.9")
        let helper = box.home.appendingPathComponent(".local/share/1passagent/keychain/1passagent-keychain")
        let helperBefore = try Data(contentsOf: helper)

        // An earlier run that was interrupted between two steps must not send the switch astray.
        let root = box.home.appendingPathComponent(".local/share/1passagent")
        try files.createSymbolicLink(at: root.appendingPathComponent("current.new"), withDestinationURL: root.appendingPathComponent("versions/0.0.9"))
        let upgrade = try install("--from", Sandbox.products.path)
        XCTAssertEqual(upgrade.status, 0, upgrade.text)
        XCTAssertNotEqual(try version(), "1passagent 0.0.9")
        XCTAssertEqual(try Data(contentsOf: helper), helperBefore, "升级不更换钥匙串组件")
        XCTAssertEqual(try install("--from", Sandbox.products.path).status, 0, "重复安装没有影响")

        let doctor = try box.run("doctor")
        XCTAssertTrue(doctor.output.contains("用途卡：可以显示"), doctor.text)
        XCTAssertEqual(box.calls.count, 0, "诊断不访问 1Password")

        XCTAssertEqual(try install("--rollback").status, 0)
        XCTAssertEqual(try version(), "1passagent 0.0.9")
        XCTAssertEqual(try install("--uninstall").status, 0)
        XCTAssertFalse(files.fileExists(atPath: bin.appendingPathComponent("1passagent").path))
        XCTAssertFalse(files.fileExists(atPath: box.home.appendingPathComponent(".agents/skills/1passagent").path))
        for name in ["op-why", "fnox-why", "opencli-fill"] {
            XCTAssertEqual(try String(contentsOf: bin.appendingPathComponent(name), encoding: .utf8), "原有工具 \(name)")
        }

        // Someone else's link stays, even when its target is not available right now.
        let skill = box.home.appendingPathComponent(".agents/skills/1passagent")
        try files.createSymbolicLink(at: skill, withDestinationURL: box.home.appendingPathComponent("不在这里"))
        XCTAssertEqual(try install("--from", old.path).status, 1)
        XCTAssertNotNil(try? files.destinationOfSymbolicLink(atPath: skill.path))
        try files.removeItem(at: skill)

        try "别的程序".write(to: bin.appendingPathComponent("1passagent"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try install("--from", old.path).status, 1, "同名文件不是本项目的，不覆盖")
        XCTAssertEqual(try String(contentsOf: bin.appendingPathComponent("1passagent"), encoding: .utf8), "别的程序")
    }
}
