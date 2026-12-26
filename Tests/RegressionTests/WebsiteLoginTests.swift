import XCTest
@testable import PassAgentCore

/// Exercises the real CLI, broker and WebKit. Nothing here navigates to a remote host.
final class WebsiteLoginTests: XCTestCase {
    private let site = "https://shop.example.com"
    private let vault = String(repeating: "a", count: 26)
    private let item = String(repeating: "r", count: 26)
    private let username = "ops@example.com"
    private let password = "website-login-fixture"
    private let code = "0" + String(repeating: "7", count: 7)
    private var command: [String] {
        ["login", "--site", site, "--session", "shop", "--profile", "work", "--reason", "登录模拟商店查看订单",
         "--unattended", "--allow-otp", "--submit", "--json"]
    }

    private func login(_ id: String, at url: String) -> [String: Any] {
        var entry = Sandbox.login(id, "Test store", url: url, password: password)
        entry["vault"] = ["id": vault, "name": "AI"]
        var factor = Sandbox.field("factor", "otpauth://totp/demo?secret=synthetic-only&digits=8", "OTP")
        factor["synthetic"] = code
        entry["fields"] = (entry["fields"] as! [[String: Any]]) + [factor]
        return entry
    }

    private func configure(_ box: Sandbox, change: (inout Settings) -> Void = { _ in }) throws {
        try box.useServiceAccount("demo", vaults: [vault])
        let file = try TaskStore(home: box.home.path).settings
        var policy = try Settings.load(file)
        policy.vaultIDs = ["AI": vault]
        policy.allowedVaults = ["AI"]
        policy.loginVaults = ["AI"]
        policy.otpVaults = ["AI"]
        policy.automaticLoginVault = "AI"
        change(&policy)
        try JSONEncoder().encode(policy).write(to: file)
    }

    /// The page verifies both factors locally and advances only after each native form submission.
    private func prepare(_ box: Sandbox) throws -> FakeBrowser {
        try configure(box)
        try box.setVault([login(item, at: site + "/login")])
        let page = FakeBrowser()
        page.address = site + "/login"
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(page.port)
        page.load("""
        <main id="stage">
          <form method="post" action="/session" onsubmit="event.preventDefault(); first(this)">
            <input name="username" type="email" autocomplete="username" required>
            <input name="password" type="password" autocomplete="current-password" required>
            <button type="submit">登录</button>
          </form>
        </main>
        <template id="challenge">
          <span class="who" data-account>\(username)</span>
          <form method="post" action="/verify" onsubmit="event.preventDefault(); second(this)">
            <label>验证器动态码<input name="otp" autocomplete="one-time-code" maxlength="8" required></label>
            <button type="submit">验证并登录</button>
          </form>
        </template>
        <script>
          window.attempts = [0, 0];
          function first(form) {
            attempts[0]++;
            if (form.elements.username.value !== '\(username)' || form.elements.password.value !== '\(password)') return;
            document.querySelector('#stage').replaceChildren(document.querySelector('#challenge').content.cloneNode(true));
          }
          function second(form) {
            attempts[1]++;
            if (form.elements.otp.value !== '\(code)') return;
            document.querySelector('#stage').innerHTML = '<span class="who" data-account>\(username)</span><h1>订单管理</h1>';
          }
        </script>
        """, at: site + "/login")
        return page
    }

    func testWebsiteAloneDiscoversAndSignsInWithoutExposingAccount() throws {
        let box = try Sandbox(), page = try prepare(box)
        let result = try box.start(command).finish()
        XCTAssertEqual(result.status, 0)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        XCTAssertEqual(reply["state"] as? String, "signed-in")
        XCTAssertEqual(page.read("window.attempts.join(',')"), "1,1")
        XCTAssertEqual(page.read("!!document.querySelector('h1')"), "true")
        XCTAssertEqual(box.calls.filter { $0.arguments.prefix(2) == ["item", "list"] }.count, 1)
        XCTAssertEqual(box.calls.filter { $0.arguments.contains("--otp") }.count, 1)
        XCTAssertTrue(box.calls.allSatisfy { $0.service == "demo" && $0.arguments.contains(vault) })
        XCTAssertTrue(box.calls.filter { $0.arguments.prefix(2) == ["item", "get"] }.allSatisfy { $0.arguments[2] == item })
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertEqual(box.records.count, 1)
        XCTAssertEqual(box.records.first?.state, .ended)
        let state = String(decoding: try JSONEncoder().encode(box.records), as: UTF8.self)
        for marker in [username, item, "Test store", "synthetic-only"] {
            XCTAssertFalse(result.text.contains(marker) || state.contains(marker))
        }
    }

    func testAmbiguousOrMissingOriginNeverReadsFields() throws {
        for duplicate in [true, false] {
            let box = try Sandbox(), page = try prepare(box)
            var entries = [login(String(repeating: "b", count: 26), at: site + ":8443/login")]
            if duplicate {
                entries.append(login(item, at: site))
                entries.append(login(String(repeating: "c", count: 26), at: site + "/different"))
            }
            try box.setVault(entries)
            XCTAssertNotEqual(try box.start(command).finish().status, 0)
            XCTAssertEqual(box.calls.count, 1)
            XCTAssertEqual(box.calls.first?.arguments.prefix(2), ["item", "list"])
            XCTAssertEqual(page.read("attempts.join(',')"), "0,0")
            XCTAssertTrue(box.cards.isEmpty)
        }
    }

    func testDisabledAutomaticLoginAndLegacyIdentityFailClosed() throws {
        for change: (inout Settings) -> Void in [
            { $0.automaticLoginVault = nil }, { $0.serviceAccounts[0].opWhyKeychain = true },
            { $0.otpVaults = nil }, { $0.loginVaults = nil }, { $0.allowedVaults = [] },
        ] {
            let box = try Sandbox(), page = try prepare(box)
            try configure(box, change: change)
            XCTAssertNotEqual(try box.start(command).finish().status, 0)
            XCTAssertTrue(box.calls.isEmpty)
            XCTAssertTrue(box.cards.isEmpty)
            XCTAssertEqual(page.read("attempts.join(',')"), "0,0")
        }
    }

    func testExplicitConsentFlagsRequiredBeforeAnyRead() throws {
        let box = try Sandbox(), page = try prepare(box)
        for flag in ["--allow-otp", "--submit", "--unattended"] {
            XCTAssertNotEqual(try box.start(command.filter { $0 != flag }).finish().status, 0)
        }
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertEqual(page.read("attempts.join(',')"), "0,0")
    }

    func testWrongBrowserOriginNeverReceivesCredentials() throws {
        let box = try Sandbox(), page = try prepare(box)
        page.address = "https://other.example.com/login"
        XCTAssertNotEqual(try box.start(command).finish().status, 0)
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertEqual(page.read("attempts.join(',')"), "0,0")
    }

    func testDeniedServiceReadStopsWithoutRetryOrFallback() throws {
        let box = try Sandbox(), page = try prepare(box)
        try box.set("service-plan", "allow deny allow")
        XCTAssertEqual(try box.start(command).finish().status, 77)
        XCTAssertEqual(try box.start(command).finish().status, 77)
        XCTAssertEqual(box.calls.map(\.service), ["demo", "demo"])
        XCTAssertEqual(box.records.first?.stop?.cause, .denied)
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertEqual(page.read("attempts.join(',')"), "0,0")
    }
}
