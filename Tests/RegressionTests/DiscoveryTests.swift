import XCTest
@testable import PassAgentCore

final class DiscoveryTests: XCTestCase {
    private let origin = "https://shop.example.com"
    private let purpose = ["--reason", "登录订单后台，用于核对订单"]
    private func setup(_ box: Sandbox, page: String = Pages.login, url: String? = nil) -> FakeBrowser {
        let browser = FakeBrowser()
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        browser.load(page, at: url ?? origin + "/login")
        return browser
    }
    private func args(_ extra: [String] = []) -> [String] {
        ["fill", "--auto", "--session", "shop", "--site", origin] + purpose + extra
    }
    private func personal(_ box: Sandbox) throws {
        var record = box.item("订单后台")
        record["vault"] = ["id":"v1", "name":"Personal"]
        try box.setVault(box.vault + [record])
    }

    func testSinglePersonalOriginInOneTerminal() throws {
        let box = try Sandbox(), browser = setup(box)
        try personal(box)
        let result = try box.start(args(["--expected-username", "ops@example.com"])).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(box.calls.map { Array($0.arguments.prefix(2)) }, [["vault","list"],["item","list"],["item","get"]])
        XCTAssertEqual(box.calls.last?.arguments[2], "shop")
        XCTAssertTrue(box.calls.dropFirst().allSatisfy { $0.arguments.contains("v1") })
        XCTAssertEqual(Set(box.calls.map(\.terminal)).count, 1)
        XCTAssertEqual(box.records.first?.tally.lookups, 2)
        XCTAssertEqual(box.records.first?.tally.reads, 1)
        XCTAssertEqual(browser.read("document.querySelector('#user').value"), "ops@example.com")
        XCTAssertEqual(browser.read("window.submits"), "0")
    }

    func testTaskScopeSkipsVaultListing() throws {
        let box = try Sandbox(), browser = setup(box)
        let task = try box.begin("--vault", "工作", "--site", origin)
        let result = try box.run("fill","--auto","--session","shop","--site",origin,"--task",task)
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertTrue(box.calls.allSatisfy { $0.arguments.contains("工作") })
        XCTAssertEqual(browser.read("window.submits"), "0")
        try box.run("task", "end", "--task", task)
    }

    func testSimilarDomainsAndWrongTypesNeverRead() throws {
        let box = try Sandbox(), browser = setup(box)
        let urls = ["https://shop.example.com.evil.test", "https://example.com", origin + ":444", "http://shop.example.com", "https://shop.example.com@evil.test"]
        var items = urls.enumerated().map { Sandbox.login("i\($0.offset)", "类似", url: $0.element, password: "fixture") }
        items.append(Sandbox.item("other", "其他", vault: "工作", category: "API_CREDENTIAL", url: origin, []))
        try box.setVault(items)
        XCTAssertEqual(try box.start(args(["--vault","工作"])).finish().status, 73)
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(browser.scripts.count, 1)
    }

    func testAmbiguousItemsStopBeforeReading() throws {
        let box = try Sandbox(), browser = setup(box)
        try box.setVault(box.vault + [Sandbox.login("extra", "另一登录", url: origin, password: "fixture")])
        let result = try box.start(args(["--vault","工作"])).finish()
        XCTAssertEqual(result.status, 73)
        XCTAssertFalse(result.text.contains("另一登录"))
        XCTAssertEqual(box.records.first?.tally.reads, 0)
        XCTAssertEqual(browser.scripts.count, 1)
    }

    func testAmbiguousVaultDoesNotEnumerateItems() throws {
        let box = try Sandbox(), browser = setup(box)
        try personal(box)
        try box.setVault(box.vault + [Sandbox.item("other", "另一登录", vault: "Private", url: origin, [])])
        XCTAssertEqual(try box.start(args()).finish().status, 73)
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(browser.scripts.count, 1)
    }

    func testAccountMismatchDoesNotFill() throws {
        let box = try Sandbox(), browser = setup(box)
        let res = try box.start(args(["--vault","工作","--expected-username","not-this-user"])).finish()
        XCTAssertEqual(res.status, 65)
        XCTAssertEqual(browser.scripts.count, 1)
        XCTAssertEqual(browser.read("document.querySelector('#pass').value"), "")
    }

    func testSignedInAndCheckModeSkipDiscovery() throws {
        let box = try Sandbox(), browser = setup(box, page: Pages.signedIn)
        XCTAssertEqual(try box.start(args(["--account-selector",".who","--account-text","ops@example.com"])).finish().status, 0)
        browser.load(Pages.login, at: origin)
        XCTAssertEqual(try box.start(args(["--check"])).finish().status, 0)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testDeniedDirectoryStopsOnce() throws {
        let box = try Sandbox(), browser = setup(box)
        try box.set("plan", "deny allow")
        XCTAssertEqual(try box.start(args()).finish().status, 77)
        XCTAssertEqual(try box.start(args(["--vault","工作"])).finish().status, 77)
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(browser.scripts.count, 2)
    }

    func testLegacyServiceAndUnattendedNeverFallback() throws {
        let box = try Sandbox(), browser = setup(box)
        try personal(box)
        let folder = box.home.appendingPathComponent(".op-why")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = folder.appendingPathComponent("service.json")
        try Data(#"{"vaults":["v1"]}"#.utf8).write(to: config)
        chmod(config.path, 0o600)
        XCTAssertEqual(try box.start(args(["--unattended"])).finish().status, 76)
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertEqual(try box.start(args()).finish().status, 76)
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(browser.scripts.count, 2)
    }
}
