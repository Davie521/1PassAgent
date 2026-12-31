import XCTest
@testable import PassAgentCore

final class AliyunLoginFrameTests: XCTestCase {
    private let parent = "https://account.aliyun.com/login/login.htm"
    private let widget = "https://passport.aliyun.com/havanaone/login/login.htm?appName=aliyun&appEntrance=aliyun_pc_pwd&targetId=alibaba-login-iframe"
    private let target = try! LoginFrameTarget(outer: WebOrigin("https://account.aliyun.com"),
                                               receiver: WebOrigin("https://passport.aliyun.com"))
    private let html = """
        <form id="login-form">
          <input type="text" id="fm-login-id">
          <input type="password" id="fm-login-password">
          <button type="submit">登录</button>
        </form>
        """

    private func item(_ url: String, id: String = "pw", index: Int = 0) -> [String: Any] {
        ["frameId": id, "index": index, "url": url]
    }

    /// Only exercise the browser metadata checks here. The WebKit test below
    /// separately exercises the real visibility probe on the selected page.
    private func passwordFrame(_ frames: [[String: Any]], page: String? = nil) throws -> LoginFrame {
        try LoginFrame.select(frames, parent: page ?? parent, target: target) { _ in ["selected": "0"] }
    }

    func testCloudLoginFollowsVaultInsteadOfHostname() throws {
        let browser = FakeBrowser(), child = FakeBrowser(), box = try Sandbox()
        defer { child.quit(); browser.quit() }
        browser.frameWindow = child
        browser.address = parent
        browser.frames = [item(widget)]
        browser.load("""
            <iframe id="alibaba-login-box"></iframe>
            <script>Object.defineProperty(document.querySelector('iframe'), 'src', {value:'\(widget)'})</script>
            """, at: parent)
        child.load(html, at: widget)
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        try box.useServiceAccount("fixture", vaults: ["工作"])
        try box.setVault([
            Sandbox.login("first", "第一条", url: "https://aliyun.com", password: "synthetic-one"),
            Sandbox.login("second", "第二条", url: target.receiver.description, password: "synthetic-two"),
            Sandbox.login("third", "无关", url: "https://mail.aliyun.com", password: "synthetic-three")
        ])
        let options = ["fill", "--site", target.outer.description, "--profile", "work", "--page", "tab-1",
                       "--session", "shop", "--vault", "工作", "--reason", "离线核对模拟登录条目", "--unattended"]
        for mode in [["--aliyun-login-frame"], ["--login-frame", target.receiver.description]] {
            let lookup = try box.start(options + mode + ["--lookup-only"]).finish()
            XCTAssertEqual(lookup.status, 0, lookup.errors)
            XCTAssertTrue(lookup.text.contains("匹配 2 条"))
            let ambiguous = try box.start(options + mode + ["--auto"]).finish()
            XCTAssertEqual(ambiguous.status, 73, ambiguous.errors)
        }
        XCTAssertEqual(box.calls.count, 4)
        XCTAssertTrue(box.records.allSatisfy { $0.tally.biometricRequests == nil })
        XCTAssertTrue(box.calls.allSatisfy { $0.arguments.prefix(2).elementsEqual(["item", "list"]) })
        XCTAssertEqual(child.read("document.querySelector('[type=password]').value.length"), "0")

        try box.setVault([box.item("第一条")])
        let fill = try box.start(options + ["--login-frame", target.receiver.description, "--auto"]).finish()
        XCTAssertEqual(fill.status, 0, fill.errors)
        XCTAssertTrue(box.records.allSatisfy { $0.tally.biometricRequests == nil })
        XCTAssertEqual(box.calls.last?.service, "fixture")
        XCTAssertEqual(child.read("document.querySelector('[type=password]').value.length"), "13")

        child.load(html, at: widget)
        let named = try box.start(options + ["--aliyun-login-frame", "--item", "第一条"]).finish()
        XCTAssertEqual(named.status, 0, named.errors)
        XCTAssertEqual(box.calls.last?.service, "fixture")
        XCTAssertTrue(box.cards.isEmpty)
        XCTAssertEqual(child.read("document.querySelector('[type=password]').value.length"), "13")
    }

    func testOnlyOneExactPasswordWidget() throws {
        let sms = widget.replacingOccurrences(of: "_pwd", with: "_sms")
        let frame = try passwordFrame([item(sms, id: "sms"), item(widget, index: 1)])
        XCTAssertEqual(frame.index, 1)
        XCTAssertThrowsError(try passwordFrame([item(widget), item(widget, id: "other", index: 1)]))
        XCTAssertThrowsError(try passwordFrame([item(widget), item(widget + "&rnd=2", id: "other", index: 1)]))
        for url in [sms, widget + "&appEntrance=aliyun_pc_sms", widget.replacingOccurrences(of: "https:", with: "http:"),
                    widget.replacingOccurrences(of: ".com/", with: ".com.example.org/"),
                    widget.replacingOccurrences(of: ".com/", with: ".com:444/"),
                    widget.replacingOccurrences(of: "/login.htm", with: "/other.htm")] {
            XCTAssertThrowsError(try passwordFrame([item(url)]))
        }
        XCTAssertThrowsError(try passwordFrame([item(widget)], page: parent + "l"))
        XCTAssertThrowsError(try passwordFrame([item(widget)], page: "https://account.aliyun.com.example.org/login/login.htm"))
        let current = try passwordFrame([item(widget)])
        XCTAssertNotEqual(current, try passwordFrame([item(widget, id: "new")]))
        XCTAssertNotEqual(current, try passwordFrame([item(widget + "&rnd=2")]))
        XCTAssertNotEqual(current, try passwordFrame([item(widget)], page: parent + "?next=other"))
    }

    func testParentHasToShowPasswordTab() throws {
        let browser = FakeBrowser()
        defer { browser.quit() }
        // Keep the child offline. Only the visible iframe's source property is simulated.
        browser.load("""
            <iframe id="alibaba-login-box"></iframe>
            <script>Object.defineProperty(document.querySelector('iframe'), 'src', {value:'\(widget)'})</script>
            """, at: parent)
        let frame = try passwordFrame([item(widget)])
        browser.frames = [item(widget)]
        let client = Browser(port: browser.port)
        let verified = try browser.during { [parent, target] in
            try client.loginFrame(session: "shop", client.status(profile: "work"), page: "tab-1", address: parent, target: target)
        }
        XCTAssertEqual(verified, frame)
        _ = browser.read("document.querySelector('iframe').style.opacity='0'")
        XCTAssertThrowsError(try browser.during { [parent, target] in
            try client.loginFrame(session: "shop", client.status(profile: "work"), page: "tab-1", address: parent, target: target)
        })
    }

    func testGuardBeforeEvaluation() throws {
        let browser = FakeBrowser()
        defer { browser.quit() }
        browser.load(html, at: widget)
        let frame = try passwordFrame([item(widget)])
        let script = try frame.guarded("'reached'")
        XCTAssertNotEqual(browser.read(script), "reached")
        // WebKit loads one synthetic document. Supply the embedding context as lexical bindings.
        func run(_ ancestors: String, direct: Bool = true) -> String {
            browser.read("""
                (() => {
                  const top = {}, parent = \(direct ? "top" : "{}");
                  const location = {href:'\(widget)',origin:'https://passport.aliyun.com',ancestorOrigins:\(ancestors)};
                  const window = {origin:location.origin}, isSecureContext = true;
                  return \(script);
                })()
                """)
        }
        XCTAssertEqual(run("['https://account.aliyun.com']"), "reached")
        XCTAssertNotEqual(run("['https://account.aliyun.com']", direct: false), "reached")
        XCTAssertNotEqual(run("['https://elsewhere.example']"), "reached")
        XCTAssertNotEqual(run("['https://account.aliyun.com','https://elsewhere.example']"), "reached")
    }

    func testOnlyTheOriginalEmptyWidgetCanBeFilled() throws {
        let browser = FakeBrowser()
        defer { browser.quit() }
        let config: [String: Any] = [
            "site": target.receiver.description, "form": "login", "slots": ["username", "password"],
            "selectors": [String: String](), "mark": "testMark", "markForFill": true, "aliyunFrame": true
        ]
        let probe = try PageScripts.probe(config)
        let fill = try PageScripts.fill(config.merging(["values": ["username": "fixture", "password": "sample"]]) { _, new in new })
        browser.load(html, at: widget)
        XCTAssertTrue(browser.read(probe).contains(#""state":"page""#))
        XCTAssertTrue(browser.read(fill).contains(#""state":"filled""#))
        XCTAssertEqual(browser.read("document.querySelector('form').dispatchEvent(new Event('submit',{cancelable:true}))"), "false")
        XCTAssertTrue(browser.read(probe).contains("unsafe-form"))
        for change in ["document.querySelector('form').action='https://other.example/'",
                       "document.querySelector('button').formAction='https://other.example/'",
                       "document.querySelector('[type=password]').id='other'"] {
            browser.load(html, at: widget)
            _ = browser.read(probe)
            _ = browser.read(change)
            XCTAssertFalse(browser.read(fill).contains(#""state":"filled""#))
            XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"), "0")
            XCTAssertTrue(browser.read(probe).contains("unsafe-form"))
        }
        browser.load(html + html, at: widget)
        XCTAssertTrue(browser.read(probe).contains("unsafe-form"))
    }
}
