import XCTest
@testable import PassAgentCore

/// Runs the real command-line tool in its own home folder with a fake 1Password CLI and card.
/// After every command it checks that no hidden value reached the output or the state folder.
final class Sandbox {
    struct Result {
        let status: Int32, output: String, errors: String
        var text: String { output + errors }
    }

    struct Call: Decodable {
        let arguments: [String], service: String, account: String, references: [String]
        let terminal: String, session: Int, pid: Int32, environment: [String]
    }

    static let products = Bundle(for: Sandbox.self).bundleURL.deletingLastPathComponent()

    let home: URL
    var environment: Environment
    private var fake: URL { home.appendingPathComponent("fake") }

    init(folder: String = "") throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("1pa-" + TaskStore.randomHex(4) + folder)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("fake/tokens"), withIntermediateDirectories: true)
        environment = [
            "TOOL": Self.products.appendingPathComponent("1passagent").path, "HOME": home.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "CODEX_THREAD_ID": "chat-a",
            "ONEPASSAGENT_TEST_OP": Self.products.appendingPathComponent("FakeOp").path,
            "ONEPASSAGENT_TEST_KEYCHAIN": Self.products.appendingPathComponent("FakeOp").path,
            "ONEPASSAGENT_TEST_CARD": Self.products.appendingPathComponent("FakeCard").path,
            "ONEPASSAGENT_TEST_PORT": "1",
        ]
        guard !Toolset.installed(environment: environment).checksSignature else {
            throw XCTSkip("集成测试只在支持 FakeOp 的 Debug 构建中运行。")
        }
        try setVault(Self.items)
    }

    /// No broker may outlive its task. One whose task is still open has to leave when asked.
    deinit {
        for record in records {
            if record.state == .active, !record.isSingleUse { brokers(record.id).forEach { kill($0, SIGTERM) } }
            wait("任务 \(record.id) 的进程退出") { brokers(record.id).isEmpty }
            brokers(record.id).forEach { kill($0, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: Running commands

    final class Running {
        let process = Process()
        private let output = Pipe(), errors = Pipe()
        private var texts = [Data(), Data()]
        private let readers = DispatchGroup()
        private let sandbox: Sandbox

        init(_ sandbox: Sandbox, _ arguments: [String], input: String?, environment: Environment, directory: URL?, program: String? = nil) throws {
            self.sandbox = sandbox
            process.executableURL = program.map { URL(fileURLWithPath: $0) } ?? Sandbox.products.appendingPathComponent("1passagent")
            process.arguments = arguments
            process.environment = environment
            process.currentDirectoryURL = directory ?? sandbox.home
            process.standardOutput = output
            process.standardError = errors
            let feed = Pipe()
            process.standardInput = input == nil ? FileHandle.nullDevice : feed
            try process.run()
            if let input {
                feed.fileHandleForWriting.write(Data(input.utf8))
                try feed.fileHandleForWriting.close()
            }
            for (index, pipe) in [output, errors].enumerated() {
                DispatchQueue.global().async(group: readers) { [self] in texts[index] = pipe.fileHandleForReading.readDataToEndOfFile() }
            }
        }

        /// Keeps the main run loop turning, because the test web page lives there.
        func finish(file: StaticString = #filePath, line: UInt = #line) -> Result {
            let deadline = Date().addingTimeInterval(40)
            while process.isRunning || readers.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                if Date() > deadline {
                    process.terminate()
                    XCTFail("命令没有在 40 秒内结束", file: file, line: line)
                    break
                }
            }
            let result = Result(status: process.terminationStatus, output: String(decoding: texts[0], as: UTF8.self),
                                errors: String(decoding: texts[1], as: UTF8.self))
            sandbox.checkForLeaks(result.text, "命令输出", file: file, line: line)
            sandbox.checkState(file: file, line: line)
            return result
        }
    }

    func start(_ arguments: [String], input: String? = nil, chat: String? = nil, in directory: URL? = nil) throws -> Running {
        var environment = environment
        if let chat { environment["CODEX_THREAD_ID"] = chat }
        return try Running(self, arguments, input: input, environment: environment, directory: directory)
    }

    @discardableResult
    func run(_ arguments: String..., input: String? = nil, chat: String? = nil, in directory: URL? = nil,
             file: StaticString = #filePath, line: UInt = #line) throws -> Result {
        try start(arguments, input: input, chat: chat, in: directory).finish(file: file, line: line)
    }

    /// Runs the tool the way an agent does before the user has agreed to more. By default that means no
    /// network and no writing outside the project, as in Codex.
    func runConfined(_ arguments: [String], profile: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> Result {
        let path = String(cString: realpath(home.path, nil))
        let usual = "(version 1)(allow default)(deny network*)(deny file-write* (subpath \"\(path)\"))"
        return try Running(self, ["-p", profile ?? usual, environment["TOOL"]!] + arguments, input: nil, environment: environment,
                           directory: nil, program: "/usr/bin/sandbox-exec").finish(file: file, line: line)
    }

    /// Runs a shell script that finds the tool in $TOOL.
    func shell(_ script: String, file: StaticString = #filePath, line: UInt = #line) throws -> Result {
        let running = try Running(self, ["-c", script], input: nil, environment: environment, directory: nil, program: "/bin/sh")
        return running.finish(file: file, line: line)
    }

    /// Starts a task and returns its id.
    func begin(_ options: String..., chat: String? = nil) throws -> String {
        let result = try start(["task", "begin", "--reason", "读取测试凭据，用于回归测试", "--json"] + options, chat: chat).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        let json = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        return try XCTUnwrap(json?["task"] as? String)
    }

    // MARK: What happened

    var calls: [Call] {
        let text = (try? String(contentsOf: fake.appendingPathComponent("calls.jsonl"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Call.self, from: Data($0.utf8)) }
    }

    var cards: [[String: String]] {
        let text = (try? String(contentsOf: fake.appendingPathComponent("cards.jsonl"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
    }

    func record(_ id: String) throws -> TaskRecord { try TaskStore(home: home.path).load(id) }

    var records: [TaskRecord] { (try? TaskStore(home: home.path))?.recent() ?? [] }

    func brokers(_ id: String) -> [pid_t] {
        let search = Process(), output = Pipe()
        search.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        search.arguments = ["-f", "__broker \(id)"]
        search.standardOutput = output
        try? search.run()
        search.waitUntilExit()
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) }
    }

    func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, until condition: () throws -> Bool) rethrows {
        let deadline = Date().addingTimeInterval(15)
        while try !condition() {
            guard Date() < deadline else { return XCTFail("没有等到：\(what)", file: file, line: line) }
            usleep(20_000)
        }
    }

    // MARK: Preparing the fakes

    func set(_ name: String, _ text: String) throws {
        try text.write(to: fake.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func setVault(_ items: [[String: Any]]) throws {
        try JSONSerialization.data(withJSONObject: items).write(to: fake.appendingPathComponent("vault.json"), options: .atomic)
    }

    var vault: [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: fake.appendingPathComponent("vault.json")))) as? [[String: Any]] ?? []
    }

    func item(_ title: String) -> [String: Any] { vault.first { $0["title"] as? String == title } ?? [:] }

    func value(_ field: String, of title: String) -> String? {
        (item(title)["fields"] as? [[String: Any]])?.first { $0["label"] as? String == field }?["value"] as? String
    }

    func useServiceAccount(_ name: String, vaults: [String], hasToken: Bool = true) throws {
        let store = try TaskStore(home: home.path)
        try JSONEncoder().encode(Settings(serviceAccounts: [.init(name: name, vaults: vaults)])).write(to: store.settings)
        chmod(store.settings.path, 0o600)
        if hasToken { try set("tokens/\(name)", "") }
    }

    static func field(_ id: String, _ value: String, _ type: String = "STRING", purpose: String? = nil, section: String? = nil) -> [String: Any] {
        var field: [String: Any] = ["id": id, "label": id, "type": type, "value": value]
        field["purpose"] = purpose
        if let section { field["section"] = ["id": section, "label": section] }
        return field
    }

    static func item(_ id: String, _ title: String, vault: String, category: String = "LOGIN", url: String? = nil, _ fields: [[String: Any]]) -> [String: Any] {
        var item: [String: Any] = ["id": id, "title": title, "version": 3, "category": category,
                                   "vault": ["id": "id-" + vault, "name": vault], "fields": fields]
        if let url { item["urls"] = [["primary": true, "href": url]] }
        return item
    }

    static func login(_ id: String, _ title: String, url: String, password: String) -> [String: Any] {
        item(id, title, vault: "工作", url: url, [
            field("username", "ops@example.com", purpose: "USERNAME"),
            field("password", password, "CONCEALED", purpose: "PASSWORD"),
            field("notesPlain", "仓库后台，周一更换", purpose: "NOTES"),
            field("恢复码", "recovery-4411-7788", "CONCEALED", section: "安全"), field("联系人", "甲", section: "客服"),
        ])
    }

    static let deployID = "deployapi00000000000000001"

    static let items: [[String: Any]] = [
        item(deployID, "Deploy API", vault: "Development", category: "API_CREDENTIAL", [
            field("username", "deploy-bot"), field("credential", "dep-secret-9f8e7d6c", "CONCEALED"),
            field("token", "stg-secret-1a2b3c4d", "CONCEALED", section: "staging"),
        ]),
        item("database", "Database", vault: "Development", category: "DATABASE", [
            field("username", "app"), field("password", "db-pass-Zx81!\n第二行密钥", "CONCEALED"), field("empty", "", "CONCEALED"),
        ]),
        item("robot", "CI", vault: "Robots", category: "API_CREDENTIAL", [field("credential", "robot-secret-5566", "CONCEALED")]),
        login("shop", "订单后台", url: "https://shop.example.com/login", password: "shop-pass-7Kq2"),
        item("odd", "特殊条目", vault: "工作", category: "SERVER", [
            field("端口", "22", section: "旧 [delete]"), field("区域", "华东", section: "--- 服务器 ---"), field("续费日期", "1767225600", "DATE"),
        ]),
        login("twin1", "同名", url: "https://twin.example.com", password: "twin-one-3344"),
        login("twin2", "同名", url: "https://twin.example.com", password: "twin-two-5566"),
        login("keyed", "有通行密钥", url: "https://keyed.example.com", password: "keyed-pass-1212")
            .merging(["passkey": true]) { $1 },
    ]

    // MARK: Leaks

    /// Hidden values now in the vault, including generated ones.
    private var hiddenValues: [String] {
        var values: [String] = []
        for item in vault {
            for field in item["fields"] as? [[String: Any]] ?? [] {
                if let synthetic = field["synthetic"] as? String { values.append(synthetic) }
                guard ["CONCEALED", "OTP"].contains(field["type"] as? String ?? "") else { continue }
                let lines = (field["value"] as? String ?? "").split(separator: "\n").map(String.init)
                values += lines.filter { $0.count > 5 }
            }
        }
        return values
    }

    func checkForLeaks(_ text: String, _ place: String, file: StaticString = #filePath, line: UInt = #line) {
        for value in hiddenValues where text.contains(value) { XCTFail("\(place)里出现了隐藏值", file: file, line: line) }
    }

    private func checkState(file: StaticString, line: UInt) {
        let root = home.appendingPathComponent(".1passagent")
        for path in FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] ?? [] {
            if let text = try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) {
                checkForLeaks(text, "状态文件 \(path)", file: file, line: line)
            }
        }
        for call in calls { checkForLeaks(call.arguments.joined(separator: " "), "命令行参数", file: file, line: line) }
        for card in cards { checkForLeaks(card.values.joined(separator: " "), "用途卡", file: file, line: line) }
    }
}
