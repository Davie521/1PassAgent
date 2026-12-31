import XCTest
@testable import PassAgentCore

final class ServiceDiscoveryTests: XCTestCase {
    private let origin = "https://shop.example.com"
    private func prepare(_ box: Sandbox) throws -> FakeBrowser {
        let browser = FakeBrowser()
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        browser.load(Pages.login, at: origin + "/login")
        try box.useServiceAccount("local", vaults: ["Robots", "工作"])
        let url = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(url)
        settings.loginVaults = ["Robots", "工作"]
        try JSONEncoder().encode(settings).write(to: url)
        chmod(url.path, 0o600)
        return browser
    }
    private func args(_ extra: String...) -> [String] {
        ["fill", "--auto", "--session", "shop", "--site", origin, "--reason", "核对订单平台登录"] + extra
    }

    func testSingleUseDiscoveryBindsOnlyThePolicyThatSelectedTheVaults() throws {
        let box = try Sandbox(), store = try TaskStore(home: box.home.path)
        try box.useServiceAccount("original", vaults: ["AI", "Work"])
        var settings = try Settings.load(store.settings)
        settings.allowedVaults = ["AI", "Work"]
        settings.loginVaults = ["AI", "Work"]
        let original = try JSONEncoder().encode(settings)
        try original.write(to: store.settings)
        let selected = try Settings.load(store.settings)
        let scope = Scope(vaults: try XCTUnwrap(selected.loginVaults), sites: [try WebOrigin(origin)], unattended: true)
        func create() throws -> TaskRecord {
            try store.create(reason: "核对模拟登录的自动选库范围", conversation: Conversation.identify(box.environment),
                             scope: scope, isSingleUse: true, environment: box.environment, selectedSettings: selected)
        }

        // Change the file between discovery and task creation without timing a subprocess.
        var narrowed = selected, replaced = selected
        narrowed.loginVaults = ["AI"]
        replaced.serviceAccounts[0].name = "replacement"
        for (label, change) in [("search scope", narrowed), ("service identity", replaced)] {
            try JSONEncoder().encode(change).write(to: store.settings)
            XCTAssertEqual(try Settings.load(store.settings), change, label)
            XCTAssertThrowsError(try create(), label) { XCTAssertEqual(($0 as? Failure)?.exitCode, 76, label) }
            XCTAssertTrue(box.records.isEmpty, label)
        }
        try Data("{".utf8).write(to: store.settings)
        XCTAssertThrowsError(try create()) { XCTAssertEqual(($0 as? Failure)?.exitCode, 76) }
        XCTAssertTrue(box.records.isEmpty)

        try original.write(to: store.settings)
        let record = try create()
        XCTAssertEqual(record.scope.vaults, ["AI", "Work"])
        XCTAssertEqual(try store.load(record.id).settingsDigest, try TaskRecord.digest(selected, box.environment))
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testServiceDirectoryOnly() throws {
        let box = try Sandbox(), browser = try prepare(box)
        let result = try box.start(args("--lookup-only", "--unattended", "--vault", "工作")).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertTrue(result.text.contains("匹配 1 条"))
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(box.calls.first?.service, "local")
        XCTAssertEqual(box.records.first?.tally.reads, 0)
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertEqual(browser.scripts.count, 1)
    }

    func testExplicitVaultMayBeAllowedOutsideAutomaticSearch() throws {
        let box = try Sandbox(), browser = try prepare(box)
        defer { browser.quit() }
        let file = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(file)
        settings.allowedVaults = ["Robots", "工作"]
        settings.loginVaults = ["Robots"]
        try JSONEncoder().encode(settings).write(to: file)
        let result = try box.start(args("--lookup-only", "--unattended", "--vault", "工作")).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(box.calls.map { Array($0.arguments.prefix(4)) }, [["item", "list", "--vault", "工作"]])
        XCTAssertEqual(box.records.first?.tally.reads, 0)
    }

    func testConfiguredVaultsPreferServices() throws {
        let box = try Sandbox(), browser = try prepare(box)
        let options = args("--unattended", "--expected-username", "ops@example.com").filter { $0 != "--auto" }
        let result = try box.start(options).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(box.calls.map(\.service), ["local","local","local"])
        XCTAssertEqual(box.records.first?.tally.lookups, 2)
        XCTAssertEqual(box.records.first?.tally.reads, 1)
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertEqual(browser.read("window.submits"), "0")
    }
    func testLookupWithoutVaultChecksOnlyConfiguredDirectories() throws {
        let box = try Sandbox(), browser = try prepare(box)
        let options = args("--lookup-only", "--unattended").filter { $0 != "--auto" }
        let result = try box.start(options).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertTrue(result.text.contains("已查询 2 个授权库，匹配 1 条"))
        XCTAssertEqual(box.calls.map { Array($0.arguments.prefix(2)) }, [["item", "list"], ["item", "list"]])
        XCTAssertEqual(box.records.first?.tally.reads, 0)
        XCTAssertEqual(browser.scripts.count, 1)
    }
    func testCrossVaultDuplicatesNeverRead() throws {
        let box = try Sandbox(), browser = try prepare(box)
        try box.setVault(box.vault + [Sandbox.item("match", "同网站", vault:"Robots",url:origin,[])])
        XCTAssertEqual(try box.start(args()).finish().status, 73)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(box.records.first?.tally.reads, 0)
        XCTAssertEqual(browser.scripts.count, 1)
    }
    func testServiceUnavailableNoFallback() throws {
        let box = try Sandbox(), browser = try prepare(box)
        try box.set("service-plan", "deny allow")
        XCTAssertEqual(try box.start(args()).finish().status, 77)
        XCTAssertEqual(box.calls.map(\.service), ["local"])
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertEqual(browser.scripts.count, 1)
    }
    func testBridgeOnlyAcceptsScopedCalls() throws {
        let list = ["item","list","--vault","Work","--categories","Login","--format","json"]
        XCTAssertTrue(ExistingKeychain.allows(list, vaults: ["Work"]))
        XCTAssertFalse(ExistingKeychain.allows(list, vaults: ["Other"]))
        XCTAssertFalse(ExistingKeychain.allows(list + ["--reveal"], vaults: ["Work"]))
        XCTAssertFalse(ExistingKeychain.allows(["inject"], vaults: ["Work"]))
        XCTAssertFalse(ExistingKeychain.allows(["vault","list"], vaults: ["Work"]))
        let ref = try SecretReference("op://Work/Demo/password")
        let plan = ReadPlan([ref], itemOnly:["local"]) { _ in .service("local") }
        XCTAssertEqual(plan.steps, [.item(.service("local"),vault:"Work",item:"Demo",[ref])])
    }
    func testExistingComponentRoutesOnlyOriginalVaults() throws {
        let box = try Sandbox(), browser = try prepare(box)
        let config = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(config)
        settings.serviceAccounts[0].opWhyKeychain = true
        try JSONEncoder().encode(settings).write(to: config)
        chmod(config.path, 0o600)
        let old = box.home.appendingPathComponent(".op-why")
        let folder = box.home.appendingPathComponent(".local/libexec/op-why")
        for dir in [old, folder] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            chmod(dir.path, 0o700)
        }
        let helper = folder.appendingPathComponent("keychain")
        let script = """
        #!/bin/sh
        test "$1" = --exec && test "$3" = item && test "$4" = list && test "$5" = --vault || exit 2
        test "$6" = '工作' || exit 3
        printf '[]'
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        chmod(helper.path, 0o700)
        let file = old.appendingPathComponent("service.json")
        func bind(_ names: [String]) throws {
            let data: [String:Any] = ["vaults":names,"op_path":box.environment["ONEPASSAGENT_TEST_OP"]!,"keychain":true]
            try JSONSerialization.data(withJSONObject: data).write(to: file)
            chmod(file.path, 0o600)
        }
        let options = args("--lookup-only","--unattended","--vault","工作")
        try bind(["Robots","工作"])
        let ok = try box.start(options).finish()
        XCTAssertEqual(ok.status, 0, ok.errors)
        XCTAssertTrue(ok.text.contains("匹配 0 条"))
        try bind(["Robots"])
        XCTAssertEqual(try box.start(options).finish().status, 76)
        XCTAssertEqual(browser.scripts.count, 2)
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertTrue(box.cards.isEmpty)
    }
    func testVaultMetadataChecksScopeBeforeAccess() throws {
        let box = try Sandbox()
        let id = String(repeating:"a",count:26), other = String(repeating:"b",count:26)
        var item = box.item("订单后台")
        item["vault"] = ["id": id, "name": "Renamed"]
        try box.setVault([item])
        try box.useServiceAccount("local", vaults:[id])
        let args = ["vault-info","--reason","按编号核对已授权保险库","--vault",id]
        XCTAssertEqual(try box.start(args).finish().status, 76)
        XCTAssertEqual(try box.start(args + ["--unattended","--vault",other]).finish().status, 76)
        XCTAssertTrue(box.calls.isEmpty)
        let result = try box.start(args + ["--unattended"]).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(result.output,"Renamed\n")
        XCTAssertEqual(box.calls.map(\.arguments), [["vault","get",id,"--format","json"]])
        XCTAssertTrue(box.cards.isEmpty)
    }
    func testVaultPolicyPinsServiceIDAndRejectsPrivateAccess() throws {
        let box = try Sandbox(), browser = try prepare(box)
        let id = String(repeating: "a", count: 26)
        var item = box.item("订单后台")
        item["vault"] = ["id":id, "name":"Renamed"]
        try box.setVault([item])
        try box.useServiceAccount("local", vaults:[id])
        let file = try TaskStore(home:box.home.path).settings
        var config = try Settings.load(file)
        config.allowedVaults = ["Allowed", "Work"]
        config.loginVaults = ["Allowed"]
        config.vaultIDs = ["Allowed":id]
        try JSONEncoder().encode(config).write(to:file)
        chmod(file.path,0o600)
        for name in ["Personal", "private", "Company", String(repeating:"b",count:26)] {
            XCTAssertEqual(try box.start(args("--vault",name)).finish().status, 76)
            XCTAssertEqual(try box.run("exec","--reason","核对禁止读取的库","--env","T=op://"+name+"/Item/password","--","/usr/bin/true").status,76)
            XCTAssertEqual(try box.run("create","login","--reason","核对禁止写入的库","--vault",name,"--title","Test","--username","tester","--url",origin,"--generate-password").status,76)
        }
        XCTAssertTrue(box.calls.isEmpty)
        let result = try box.start(args("--unattended","--lookup-only")).finish()
        XCTAssertEqual(result.status,0,result.errors)
        XCTAssertTrue(result.text.contains("匹配 1 条"))
        XCTAssertEqual(box.calls.first?.arguments[3],id)
        XCTAssertEqual(box.calls.first?.service,"local")
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertEqual(browser.read("window.submits"),"0")
    }
}
