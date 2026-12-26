import XCTest
@testable import PassAgentCore

final class SecondFactorTests: XCTestCase {
    let origin = "https://shop.example.com"
    let itemID = String(repeating: "r", count: 26)
    let account = "ops@example.com"
    let sentinel = "0" + String(repeating: "7", count: 7)
    let challenge = "<form action=/verify onsubmit='window.sent=true;return false'><input id=otp autocomplete=one-time-code maxlength=8></form>"

    func field(_ options: String = "&digits=8") -> [String: Any] {
        var field = Sandbox.field("code", "otpauth://totp/demo?secret=synthetic-only" + options, "OTP")
        field["synthetic"] = sentinel
        return field
    }

    func setup(_ box: Sandbox) throws -> FakeBrowser {
        var item = Sandbox.login(itemID, "Demo", url: origin, password: "test-only-password")
        item["fields"] = (item["fields"] as! [[String: Any]]) + [field()]
        try box.setVault([item])
        let browser = FakeBrowser()
        browser.address = origin
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        browser.load(Pages.login)
        return browser
    }

    var scope: [String] {
        ["--vault", "工作", "--site", origin, "--item", "Demo", "--expected-username", account]
    }

    func begin(_ box: Sandbox, _ extra: [String] = []) throws -> String {
        let result = try box.start(["task", "begin", "--reason", "登录测试商店并填写动态验证码", "--allow-otp", "--json"] + scope + extra).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        let reply = try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
        return try XCTUnwrap(reply?["task"] as? String)
    }

    func fill(_ task: String, _ slots: String = "username,password") -> [String] {
        ["fill", "--task", task, "--session", "shop", "--profile", "work", "--json", "--fields", slots] + scope
    }

    func testThreeStepsDeliverOnceAndOnlyToWebKit() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        browser.load("<input name=username>")
        XCTAssertEqual(try box.start(fill(task, "username")).finish().status, 0)
        browser.load("<input type=password>")
        XCTAssertEqual(try box.start(fill(task, "password")).finish().status, 0)
        browser.load(challenge)
        let options = fill(task, "otp")
        XCTAssertEqual(try box.start(options + ["--check"]).finish().status, 0)
        XCTAssertEqual(box.calls.count, 2)
        let result = try box.start(options).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertTrue(result.output.contains("filled"))
        XCTAssertTrue(browser.read("document.querySelector('#otp').value") == sentinel)
        XCTAssertEqual(browser.read("!!window.sent"), "false")
        XCTAssertFalse(browser.scripts.contains { $0.contains("synthetic-only") })
        XCTAssertEqual(box.calls.filter { $0.arguments.last == "--otp" }.map(\.arguments),
                       [["item","get",itemID,"--vault","工作","--otp"]])
        XCTAssertEqual(box.calls.count, 5)
        XCTAssertEqual(Set(box.calls.map(\.terminal)).count, 1)
        XCTAssertEqual(box.cards.last?["action"], "填写登录动态验证码")
        browser.load(challenge)
        XCTAssertNotEqual(try box.start(options).finish().status, 0)
        XCTAssertEqual(box.calls.count, 5)
        XCTAssertEqual(try box.run("status", "--task", task, "--json").status, 0)
    }

    func testNoImplicitSecondFactorOrSharedPermission() throws {
        let box = try Sandbox(), browser = try setup(box)
        for extra in [["--agent-thread", "b"], ["--program", "/usr/bin/true"], ["--write"], ["--vault", "Other"]] {
            let options = ["task","begin","--allow-otp","--reason","测试验证码授权"] + scope + extra
            XCTAssertEqual(try box.start(options).finish().status, 76)
        }
        let ordinary = try box.begin("--vault", "工作", "--site", origin)
        browser.load(challenge)
        XCTAssertEqual(try box.start(fill(ordinary, "otp")).finish().status, 76)
        let task = try begin(box)
        XCTAssertEqual(try box.start(fill(task, "password,otp")).finish().status, 64)
        XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 76)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testAccountTabAndOriginAreBound() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        XCTAssertEqual(try box.start(fill(task).map { $0 == account ? "other" : $0 }).finish().status, 76)
        XCTAssertEqual(try box.start(fill(task).map { $0 == "work" ? "different" : $0 } + ["--check"]).finish().status, 65)
        XCTAssertEqual(try box.start(fill(task)).finish().status, 0)
        browser.load(challenge)
        browser.address = nil
        XCTAssertEqual(try box.start(fill(task, "otp") + ["--check"]).finish().status, 65)
        browser.address = origin
        browser.tab = "other"
        XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 76)
        XCTAssertEqual(box.calls.count, 1)
    }

    func testAmbiguousHiddenWrongTypeAndCrossOriginNeverRead() throws {
        for html in ["<input name=q>", "<input id=otp type=hidden>", "<input id=otp type=email>",
                     "<input id=otp readonly>", "<input id=otp value=prefilled>", challenge + challenge,
                     "<form action='https://elsewhere.test/'><input id=otp></form>",
                     "<base href='https://elsewhere.test/'><form action='next'><input id=otp></form>",
                     "<form><input id=otp><button formaction='https://elsewhere.test/'></button></form>"] {
            // Every invalid bound delivery stops its own task, even before the first read.
            let box = try Sandbox(), browser = try setup(box), task = try begin(box)
            browser.load(html)
            XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 65)
            XCTAssertTrue(box.calls.isEmpty)
            XCTAssertEqual(try box.record(task).state, .stopped)
        }
    }

    func testBoundFlowNeedsOnlyOneProbePerDelivery() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        for fields in ["username,password", "otp"] {
            if fields == "otp" { browser.load(challenge) }
            let before = browser.requestCount, args = fill(task, fields)
            XCTAssertEqual(try box.start(args + ["--check"]).finish().status, 0)
            XCTAssertEqual(browser.requestCount - before, 3)
            XCTAssertEqual(try box.start(args).finish().status, 0)
            XCTAssertEqual(browser.requestCount - before, 8)
        }
        XCTAssertEqual(box.calls.count, 4)
        XCTAssertEqual(browser.requestCount, 16)
    }

    func testBrokerRejectsUnverifiedOriginAndProfileBeforeReading() throws {
        for missing in [false, true] {
            let box = try Sandbox(), browser = try setup(box), task = try begin(box)
            if missing { browser.address = nil }
            let args = fill(task).map { !missing && $0 == "work" ? "different" : $0 }
            XCTAssertEqual(try box.start(args).finish().status, 65)
            XCTAssertTrue(box.calls.isEmpty)
            XCTAssertEqual(try box.record(task).state, .stopped)
        }
    }

    func testNumericChallengeCannotBeMistakenForLoginOrPassword() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        browser.load("<span id=account>ops@example.com</span><input type=number autocomplete=one-time-code>")
        let result = try box.start(fill(task) + ["--account-selector", "#account", "--account-text", account]).finish()
        XCTAssertEqual(result.status, 65)
        XCTAssertFalse(result.output.contains("signed-in"))
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testBoundSignedInReadsNothing() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        browser.load(Pages.signedIn)
        let result = try box.start(fill(task) + ["--account-selector", ".who", "--account-text", account]).finish()
        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("signed-in"))
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testChangedVersionStopsBeforeOTP() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        XCTAssertEqual(try box.start(fill(task)).finish().status, 0)
        browser.load(challenge)
        try box.setVault([box.vault[0].merging(["version": 4]) { _, new in new }])
        XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 65)
        XCTAssertFalse(box.calls.contains { $0.arguments.last == "--otp" })
        XCTAssertEqual(try box.record(task).state, .stopped)
    }

    func testServiceRequiresNativeOptIn() throws {
        let box = try Sandbox(), browser = try setup(box)
        try box.useServiceAccount("ci", vaults: ["工作"])
        let denied = try begin(box, ["--unattended"])
        XCTAssertEqual(try box.start(fill(denied)).finish().status, 76)
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertFalse(ExistingKeychain.allows(["item","get",itemID,"--vault","工作","--otp"], vaults: ["工作"]))
        XCTAssertEqual(browser.read("document.querySelector('#pass').value.length"), "0")
    }

    func testServiceUsesOnlyOptedInIdentity() throws {
        let box = try Sandbox(), browser = try setup(box)
        try box.useServiceAccount("ci", vaults: ["工作"])
        let file = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(file)
        settings.otpVaults = ["工作"]
        try JSONEncoder().encode(settings).write(to: file)
        let task = try begin(box, ["--unattended"])
        XCTAssertEqual(try box.start(fill(task)).finish().status, 0)
        browser.load(challenge)
        let result = try box.start(fill(task, "otp")).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(box.calls.map(\.service), Array(repeating: "ci", count: 4))
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertTrue(browser.read("document.querySelector('#otp').value") == sentinel)
    }

    func testServiceOTPFailureDoesNotSwitchIdentity() throws {
        let box = try Sandbox(), browser = try setup(box)
        try box.useServiceAccount("ci", vaults: ["工作"])
        let file = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(file)
        settings.otpVaults = ["工作"]
        try JSONEncoder().encode(settings).write(to: file)
        try box.set("service-plan", "allow allow fail allow")
        let task = try begin(box, ["--unattended"])
        XCTAssertEqual(try box.start(fill(task)).finish().status, 0)
        browser.load(challenge)
        XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 69)
        XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 77)
        XCTAssertEqual(box.calls.map(\.service), ["ci", "ci", "ci"])
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertEqual(browser.read("document.querySelector('#otp').value.length"), "0")
    }

    func testDenialOfCodeStopsTaskWithoutRetry() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        try box.set("plan", "allow allow deny allow")
        XCTAssertEqual(try box.start(fill(task)).finish().status, 0)
        browser.load(challenge)
        for _ in 0..<2 { XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 77) }
        XCTAssertEqual(try box.record(task).stop?.cause, .denied)
        XCTAssertEqual(box.calls.count, 3)
        XCTAssertEqual(browser.read("document.querySelector('#otp').value.length"), "0")
    }

    func testInvalidCodeNeverDelivered() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        try box.set("plan", "allow allow bad-code")
        XCTAssertEqual(try box.start(fill(task)).finish().status, 0)
        browser.load(challenge)
        XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 69)
        XCTAssertEqual(browser.read("document.querySelector('#otp').value.length"), "0")
        XCTAssertEqual(try box.record(task).state, .stopped)
    }

    func testChangedFormDuringAuthorization() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        XCTAssertEqual(try box.start(fill(task)).finish().status, 0)
        browser.load(challenge)
        let count = browser.scripts.count
        browser.beforeScript = { if $0 == count + 1 { browser.navigate("document.forms[0].action='https://elsewhere.test/'") } }
        XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 65)
        XCTAssertEqual(browser.read("document.querySelector('#otp').value.length"), "0")
    }

    func testStopWhileCodePendingNeverFills() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        try box.set("plan", "allow allow hold-allow")
        XCTAssertEqual(try box.start(fill(task)).finish().status, 0)
        browser.load(challenge)
        let pending = try box.start(fill(task, "otp"))
        let limit = Date().addingTimeInterval(18)
        while box.calls.count < 3 && Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(box.calls.count, 3)
        XCTAssertEqual(try box.run("task", "stop", "--task", task).status, 0)
        XCTAssertEqual(pending.finish().status, 77)
        XCTAssertEqual(try box.record(task).stop?.cause, .cancelled)
        XCTAssertEqual(browser.read("document.querySelector('#otp').value.length"), "0")
    }

    func testRestartCannotResumeChallenge() throws {
        let box = try Sandbox(), browser = try setup(box)
        box.environment["ONEPASSAGENT_TEST_IDLE_LIMIT"] = "0.2"
        let task = try begin(box)
        XCTAssertEqual(try box.start(fill(task)).finish().status, 0)
        box.wait("任务进程空闲退出") { box.brokers(task).isEmpty }
        browser.load(challenge)
        XCTAssertEqual(try box.start(fill(task, "otp")).finish().status, 76)
        XCTAssertEqual(box.calls.count, 1)
    }

    func testAccountChangesDuringPageFill() throws {
        let box = try Sandbox(), browser = try setup(box), task = try begin(box)
        browser.load("<span id=account>ops@example.com</span>" + Pages.login)
        browser.beforeScript = { if $0 == 1 { browser.navigate("document.getElementById('account').textContent='other'") } }
        let args = fill(task) + ["--account-selector", "#account", "--account-text", account]
        XCTAssertEqual(try box.start(args).finish().status, 65)
        XCTAssertEqual(browser.read("document.querySelector('#pass').value.length"), "0")
    }

    func testExpiryAndCancellationUseNoRealClockOrCodes() throws {
        func format(_ fields: [[String: Any]]) throws -> OTPFormat {
            try OTPFormat(ItemDocument(JSONSerialization.data(withJSONObject: ["id": itemID, "fields": fields])))
        }
        for bad in [[], [field(), field()], [field("&period=45")], [field("&digits=6&digits=8")]] {
            XCTAssertThrowsError(try format(bad))
        }
        let valid = try format([field()])
        for malformed in ["", "invalid", sentinel + "\n\n", sentinel + " "] {
            XCTAssertThrowsError(try valid.parse(Data(malformed.utf8)))
        }
        var time = 28.0
        let window = try valid.window(now: { time }, sleep: { time += $0 }) {}
        XCTAssertTrue(window.contains(31))
        XCTAssertFalse(window.contains(56))
        XCTAssertFalse(window.contains(61))
        XCTAssertThrowsError(try valid.window(now: { 29 }, sleep: { _ in }) { throw Failure(.stopped, "取消") })
    }
}
