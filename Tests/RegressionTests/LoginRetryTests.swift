import XCTest
@testable import PassAgentCore

final class LoginRetryTests: XCTestCase {
    private let site = "https://portal.example.com"

    private func login() throws -> LoginJob {
        var job = LoginJob(vault: "First", item: "fixture", site: try WebOrigin(site),
                           page: "tab", fields: [.username, .password])
        job.automatic = true
        job.additionalVaults = ["Second"]
        return job
    }

    private func start(_ store: TaskStore, approving: [String] = []) throws -> TaskRecord {
        try store.create(reason: "核对模拟目录的重试范围", conversation: "fixture",
                         scope: Scope(vaults: ["First", "Second"], sites: [WebOrigin(site)], unattended: true),
                         approvedRetries: approving)
    }

    func testCLIAllowsCorrectedVaultScopeButStillBlocksIdenticalRetry() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        browser.address = site
        browser.load(Pages.login, at: site)
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        let vaults = ["First", "Second"]
        try box.useServiceAccount("fixture", vaults: vaults)
        let config = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(config)
        settings.loginVaults = vaults
        try JSONEncoder().encode(settings).write(to: config)
        chmod(config.path, 0o600)
        try box.set("service-plan", "allow fail allow")
        let args = ["fill", "--session", "shop", "--site", site, "--auto", "--lookup-only",
                    "--unattended", "--reason", "核对模拟目录的重试范围"]
        XCTAssertEqual(try box.start(args).finish().status, 69)
        let id = try XCTUnwrap(box.records.first?.stop?.id)
        XCTAssertEqual(try box.start(args + ["--vault", "First"]).finish().status, 0)
        XCTAssertEqual(try box.start(args).finish().status, 77)
        XCTAssertEqual(box.calls.count, 3)
        XCTAssertEqual(try box.start(args + ["--retry-approved", id]).finish().status, 0)
        XCTAssertEqual(box.calls.count, 5)
        XCTAssertTrue(box.calls.allSatisfy { $0.arguments.prefix(2).elementsEqual(["item", "list"]) })
    }

    func testLookupFailureRetainsOnlyItsOwnScope() throws {
        let box = try Sandbox()
        let store = try TaskStore(home: box.home.path)
        var first = try login()
        first.lookupOnly = true
        first.expectedUsername = "Fixture@example.com"
        let stop = try store.stop(start(store).id, .failed, step: "测试", message: "目录不可用", job: .login(first))
        let next = try start(store)

        var reordered = first
        reordered.vault = "SECOND"
        reordered.additionalVaults = ["first"]
        reordered.page = "another-tab"
        reordered.fields.reverse()
        XCTAssertThrowsError(try store.checkEarlierStops(next, .login(reordered)))

        var changed = first
        changed.additionalVaults = []
        XCTAssertNoThrow(try store.checkEarlierStops(next, .login(changed)))
        changed = first
        changed.lookupOnly = false
        XCTAssertNoThrow(try store.checkEarlierStops(next, .login(changed)))
        changed = first
        changed.expectedUsername = "fixture@example.com"
        XCTAssertNoThrow(try store.checkEarlierStops(next, .login(changed)))
        let approved = try start(store, approving: [stop.id])
        XCTAssertNoThrow(try store.checkEarlierStops(approved, .login(first)))
        let data = try Data(contentsOf: store.root.appendingPathComponent("stops.json"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("example.com"))
    }

    func testNamedLoginSeparatesParentAndReceiverButIgnoresEphemeralIDs() throws {
        var named = try login()
        named.additionalVaults = []
        named.automatic = false
        let original = Job.login(named).requestKey
        var different = named
        different.site = try WebOrigin("https://other.example.com")
        XCTAssertNotEqual(Job.login(different).requestKey, original)
        named.frameBinding = LoginFrameBinding(receiver: try WebOrigin("https://auth.example.com"),
                                               session: "session", profile: "profile", fingerprint: "initial")
        let embedded = Job.login(named).requestKey
        XCTAssertNotEqual(embedded, original)
        named.frameBinding = LoginFrameBinding(receiver: try WebOrigin("https://auth.example.com"),
                                               session: "session", profile: "profile", fingerprint: "refreshed")
        XCTAssertEqual(Job.login(named).requestKey, embedded)
        named.frameBinding = LoginFrameBinding(receiver: try WebOrigin("https://sso.example.com"),
                                               session: "session", profile: "profile", fingerprint: "initial")
        XCTAssertNotEqual(Job.login(named).requestKey, embedded)
    }

    func testOldStopRemainsEffectiveAndNewRecordsRetainLegacyDigest() throws {
        let box = try Sandbox(), store = try TaskStore(home: box.home.path)
        let job = try login()
        let note = try store.stop(start(store).id, .failed, step: "测试", message: "查询失败", job: .login(job))
        let path = store.root.appendingPathComponent("stops.json")
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [[String: Any]])
        let oldKey = Conversation.digest("auto-https://portal.example.com\nfirst\nfixture\npassword\nusername")
        XCTAssertEqual(records[0]["request"] as? String, oldKey)
        XCTAssertNotNil(records[0].removeValue(forKey: "loginRequest"))
        try JSONSerialization.data(withJSONObject: records).write(to: path)
        let next = try start(store)
        XCTAssertThrowsError(try store.checkEarlierStops(next, .login(job)))
        let approved = try start(store, approving: [note.id])
        XCTAssertNoThrow(try store.checkEarlierStops(approved, .login(job)))
    }

    func testRetryApprovalDoesNotCoverDistinctFailureInSameVault() throws {
        let box = try Sandbox(), store = try TaskStore(home: box.home.path)
        let one = try login()
        var two = one
        two.lookupOnly = true
        let first = try store.stop(start(store).id, .failed, step: "测试", message: "失败一", job: .login(one))
        let second = try store.stop(start(store).id, .failed, step: "测试", message: "失败二", job: .login(two))
        let approved = try start(store, approving: [second.id])
        XCTAssertNoThrow(try store.checkEarlierStops(approved, .login(two)))
        XCTAssertThrowsError(try store.checkEarlierStops(approved, .login(one))) { error in
            XCTAssertTrue((error as? Failure)?.message.contains(first.id) == true)
        }
    }

    func testUserStopsStillApplyToOtherLoginForms() throws {
        for cause: StopCause in [.denied, .timedOut, .cancelled, .disconnected] {
            let box = try Sandbox(), store = try TaskStore(home: box.home.path)
            let sibling = try start(store)
            let first = try login()
            let note = try store.stop(start(store).id, cause, step: "测试", message: "已停止", job: .login(first))
            var other = first
            other.lookupOnly = true
            other.expectedUsername = "other@example.com"
            other.site = try WebOrigin("https://other.example.com")
            XCTAssertThrowsError(try store.checkEarlierStops(sibling, .login(other)))
            XCTAssertThrowsError(try start(store))
            let approved = try start(store, approving: [note.id])
            XCTAssertNoThrow(try store.checkEarlierStops(approved, .login(first)))
        }
    }

    func testDifferentUserStopsInSameVaultNeedSeparateApproval() throws {
        let box = try Sandbox(), store = try TaskStore(home: box.home.path)
        let a = try start(store), b = try start(store)
        let one = try login()
        var two = one
        two.expectedUsername = "other@example.com"
        let refused = try store.stop(a.id, .denied, step: "核对", message: "拒绝", job: .login(one))
        let timeout = try store.stop(b.id, .timedOut, step: "核对", message: "超时", job: .login(two))
        XCTAssertThrowsError(try start(store, approving: [timeout.id]))
        XCTAssertThrowsError(try start(store, approving: [refused.id]))
        XCTAssertNoThrow(try start(store, approving: [timeout.id, refused.id]))
        XCTAssertTrue(box.calls.isEmpty)
    }
}
