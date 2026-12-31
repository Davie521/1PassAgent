import XCTest
@testable import PassAgentCore

/// End-to-end fill and directory lookup using only FakeOp and local WebKit fixtures.
final class EmbeddedLoginTests: XCTestCase {
    private let outer = "https://store.example.com.cn"
    private let receiver = "https://login.example.com.cn"
    private let root = "https://example.com.cn"

    private func prepare(_ box: Sandbox, _ browser: FakeBrowser, frame: String? = nil) throws {
        let address = (frame ?? receiver) + "/login"
        let widget = FakeBrowser()
        widget.load(Pages.login.replacingOccurrences(of: "<form ", with: "<form method=post "), at: address)
        browser.frameWindow = widget
        browser.frames = [["index": 0, "frameId": "fixture-id", "url": address]]
        browser.address = outer + "/account"
        browser.load("""
            <iframe></iframe>
            <script>Object.defineProperty(document.querySelector('iframe'), 'src', {value:'\(address)'})</script>
            """, at: outer + "/account")
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        try box.useServiceAccount("fixture", vaults: ["工作"])
    }

    private func args(_ frame: String, lookup: Bool = false) -> [String] {
        ["fill", "--site", outer, "--session", "shop", "--profile", "work", "--page", "tab-1",
         "--login-frame", frame, "--vault", "工作", "--unattended", "--auto",
         "--reason", "检查模拟外层和嵌入登录网址"] + (lookup ? ["--lookup-only"] : [])
    }

    private func loadAlternateMode(_ browser: FakeBrowser) {
        // The password frame comes first in the DOM but last in Chrome's frame list.
        // The hidden alternative shares its origin. No document visits an external site.
        browser.frames = [
            ["index": 0, "frameId": "other", "url": "https://other.example.org/widget"],
            ["index": 1, "frameId": "sms", "url": receiver + "/sms"],
            ["index": 2, "frameId": "password", "url": receiver + "/login"]
        ]
        browser.load("""
            <iframe id="password"></iframe><iframe id="sms" hidden></iframe>
            <script>
              Object.defineProperty(document.getElementById('password'), 'src', {value:'\(receiver)/login'});
              Object.defineProperty(document.getElementById('sms'), 'src', {value:'\(receiver)/sms'});
            </script>
            """, at: outer + "/account")
    }

    func testOneVisibleLoginAmongAlternateModesUsesOriginalFrameIndex() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.frameWindow?.quit(); browser.quit() }
        try prepare(box, browser)
        loadAlternateMode(browser)
        let client = Browser(port: browser.port)
        let target = try LoginFrameTarget(outer: WebOrigin(outer), receiver: WebOrigin(receiver))
        let visible = try browser.during {
            try client.loginFrame(session: "shop", client.status(profile: "work"), page: browser.tab,
                                  address: browser.address, target: target)
        }
        XCTAssertEqual(visible.index, 2)
        try box.setVault([Sandbox.login("entry", "模拟", url: outer, password: "fixture-login")])
        let result = try box.start(args(receiver)).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(box.records.first?.tally.reads, 1)
        XCTAssertEqual(browser.frameWindow?.read("document.querySelector('#pass').value.length"), "13")
        XCTAssertEqual(browser.frameWindow?.read("window.submits"), "0")
    }

    func testAmbiguousOrMissingVisibleFrameStopsBeforeLookup() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.frameWindow?.quit(); browser.quit() }
        try prepare(box, browser)
        loadAlternateMode(browser)
        _ = browser.read("document.querySelector('#sms').hidden = false")
        XCTAssertEqual(try box.start(args(receiver)).finish().status, 65)
        _ = browser.read("document.querySelector('#sms').hidden = document.querySelector('#password').hidden = true")
        XCTAssertEqual(try box.start(args(receiver)).finish().status, 65)
        _ = browser.read("document.querySelector('#password').hidden = false")
        browser.frames[1]["url"] = receiver + "/login"
        XCTAssertEqual(try box.start(args(receiver)).finish().status, 65)
        browser.frames[1]["url"] = receiver + "/unmatched"
        XCTAssertEqual(try box.start(args(receiver)).finish().status, 65)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testSwitchingVisibleFrameDuringReadPreventsDelivery() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.frameWindow?.quit(); browser.quit() }
        try prepare(box, browser)
        loadAlternateMode(browser)
        try box.setVault([Sandbox.login("entry", "模拟", url: outer, password: "fixture-login")])
        browser.beforeSessions = { [weak browser] count in
            // Third inspection occurs immediately before the broker would deliver.
            if count == 3 {
                browser?.navigate("document.querySelector('#password').hidden = true; document.querySelector('#sms').hidden = false")
            }
        }
        let result = try box.start(args(receiver)).finish()
        XCTAssertEqual(result.status, 65, result.errors)
        XCTAssertEqual(box.records.first?.tally.reads, 1)
        XCTAssertEqual(browser.frameWindow?.read("document.querySelector('#user').value.length"), "0")
        XCTAssertEqual(browser.frameWindow?.read("document.querySelector('#pass').value.length"), "0")
    }

    func testOuterOrFrameOrSavedRootEachWorksAlone() throws {
        for saved in [outer, receiver, root] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.frameWindow?.quit(); browser.quit() }
            try prepare(box, browser)
            try box.setVault([Sandbox.login("entry", "模拟", url: saved, password: "fixture-login")])
            let result = try box.start(args(receiver)).finish()
            XCTAssertEqual(result.status, 0, "\(saved) \(result.errors)")
            XCTAssertEqual(box.records.first?.tally.reads, 1)
            XCTAssertEqual(browser.frameWindow?.read("document.querySelector('#pass').value.length"), "13")
            XCTAssertEqual(browser.frameWindow?.read("window.submits"), "0")
            XCTAssertEqual(browser.read("document.querySelectorAll('input').length"), "0")
        }
    }

    func testCountItemsNotURLsAndRefuseAmbiguousFill() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.frameWindow?.quit(); browser.quit() }
        try prepare(box, browser)
        var item = Sandbox.login("one", "第一条", url: outer, password: "fixture-one")
        item["urls"] = [root, receiver, outer].map { ["href": $0] }
        try box.setVault([item])
        let first = try box.start(args(receiver, lookup: true)).finish()
        XCTAssertTrue(first.text.contains("匹配 1 条"), first.errors)
        try box.setVault([item, Sandbox.login("two", "第二条", url: receiver, password: "fixture-two")])
        let second = try box.start(args(receiver, lookup: true)).finish()
        XCTAssertTrue(second.text.contains("匹配 2 条"), second.errors)
        XCTAssertEqual(try box.start(args(receiver)).finish().status, 73)
        XCTAssertTrue(box.calls.allSatisfy { $0.arguments.prefix(2).elementsEqual(["item", "list"]) })
    }

    func testNoBroadSiblingSuffixOrTenantMatch() throws {
        let target = try LoginFrameTarget(outer: WebOrigin(outer), receiver: WebOrigin(receiver))
        XCTAssertEqual(target.savedOrigins, try Set([outer, receiver, root].map { try WebOrigin($0) }))
        let hosted = try LoginFrameTarget(outer: WebOrigin("https://docs.client.github.io"),
                                          receiver: WebOrigin("https://auth.client.github.io"))
        XCTAssertEqual(hosted.outerDomain?.host, "client.github.io")
        XCTAssertTrue(hosted.sameSite)
        XCTAssertFalse(hosted.savedOrigins.contains(try WebOrigin("https://github.io")))
        XCTAssertFalse(hosted.savedOrigins.contains(try WebOrigin("https://other.github.io")))
        XCTAssertThrowsError(try LoginFrameTarget(outer: WebOrigin(outer), receiver: WebOrigin("http://127.0.0.1")))
        XCTAssertThrowsError(try LoginFrameTarget(outer: WebOrigin(outer), receiver: WebOrigin(outer)))
        let custom = try LoginFrameTarget(outer: WebOrigin(outer + ":8443"), receiver: WebOrigin(receiver))
        XCTAssertFalse(custom.savedOrigins.contains(try WebOrigin(root)))
    }

    func testChangingFrameBeforeBrokerCheckReadsNothing() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.frameWindow?.quit(); browser.quit() }
        try prepare(box, browser)
        browser.beforeSessions = { [weak browser] count in
            if count == 2 { browser?.frames[0]["frameId"] = "replaced" }
        }
        XCTAssertEqual(try box.start(args(receiver)).finish().status, 65)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testThirdPartyReceiverNeedsExplicitEntryToFill() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.frameWindow?.quit(); browser.quit() }
        let thirdParty = "https://login.auth-provider.net"
        try prepare(box, browser, frame: thirdParty)
        try box.setVault([Sandbox.login("one", "模拟", url: outer, password: "fixture-login")])
        XCTAssertEqual(try box.start(args(receiver)).finish().status, 65)
        XCTAssertEqual(try box.start(args(thirdParty)).finish().status, 76)
        XCTAssertTrue(box.calls.isEmpty)
        var explicit = args(thirdParty).filter { $0 != "--auto" }
        explicit += ["--item", "模拟"]
        let result = try box.start(explicit).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(browser.frameWindow?.read("document.querySelector('#pass').value.length"), "13")
    }
}
