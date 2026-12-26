import XCTest
@testable import PassAgentCore

/// Exercises actual DOM submit events, intercepted in the fixture before any network request.
final class AutomaticFormTests: XCTestCase {
    private let browser = FakeBrowser()
    private let origin = "https://shop.example.com"
    private let user = "<input name=username autocomplete=username>"
    private let pass = "<input type=password name=password autocomplete=current-password>"
    private let code = "<label>验证器动态码<input type=password name=otp autocomplete=one-time-code></label>"
    private let login = "<button type=submit>登录 →</button>"

    private func load(_ body: String, form: String = "method=post action=/session", prefix: String = "") {
        browser.address = origin + "/login"
        browser.load("""
        <script>window.submits=0;window.clicks=0</script>
        \(prefix)<form \(form) onclick='window.clicks++' onsubmit='window.submits++;return false'>
        \(body)</form>
        """)
    }

    private func page(_ fields: [String], automatic: Bool = true) throws -> LoginPage {
        var request = LoginPage.Request(session: "shop", site: try WebOrigin(origin), slots: fields)
        request.profile = "work"
        request.submitLogin = automatic
        return LoginPage(browser: Browser(port: browser.port), request: request)
    }

    private func inspect(_ page: LoginPage) throws -> LoginPage.Visit {
        guard case .needsLogin(let visit) = try browser.during({ try page.inspect() }) else {
            throw Failure(.page, "测试页面不是登录表单。")
        }
        return visit
    }

    private func deliver(_ page: LoginPage, after change: String? = nil) throws {
        let visit = try inspect(page)
        if let change { _ = browser.read(change) }
        let now = Date().timeIntervalSince1970
        let window = visit.slots == ["otp"] ? (now - 1)..<(now + 10) : nil
        let fixture = ["username": "tester", "password": "fixture-only", "otp": String(repeating: "3", count: 6)]
        try browser.during { try page.fill(fixture, in: visit, window: window) }
    }

    func testLoginUsernamePasswordAndAuthenticatorSubmitExactlyOnce() throws {
        for (slots, body) in [
            (["username"], user + "<button>下一步</button>"),
            (["username", "password"], user + pass + login),
            (["password"], pass + "<input type=submit value='Sign In'>"),
            (["otp"], code + "<button>验证并登录</button>")
        ] {
            load(body)
            try deliver(page(slots))
            XCTAssertEqual(browser.read("window.submits"), "1")
            XCTAssertEqual(browser.read("window.clicks"), "0")
        }
    }

    func testOnlyDedicatedRequestCanSubmit() throws {
        load(user + pass + login)
        try deliver(page(["username", "password"], automatic: false))
        XCTAssertEqual(browser.read("window.submits"), "0")
        let plain = try page(["username", "password"], automatic: false)
        let visit = try inspect(plain), automatic = try page(["username", "password"])
        XCTAssertThrowsError(try browser.during { try automatic.fill(["username":"tester", "password":"fixture-only"], in: visit) })
        XCTAssertEqual(browser.read("window.submits"), "0")
    }

    func testRejectsAmbiguityUnsafeDestinationAndUnrelatedActions() throws {
        for form in ["action=/session", "method=get", "method=post target=_blank",
                     "method=post action=https://elsewhere.example/", "method=post action=/password/reset"] {
            load(user + pass + login, form: form)
            XCTAssertThrowsError(try inspect(page(["username", "password"])))
        }
        for button in [login + login, "<button>注册</button>", "<button>购买</button>", "<button disabled>登录</button>",
                       "<button type=button>登录</button>", "<button formmethod=get>登录</button>",
                       "<button formaction=/another>登录</button>", "<button formtarget=_blank>登录</button>"] {
            load(user + pass + button)
            XCTAssertThrowsError(try inspect(page(["username","password"])))
        }
        load(user + pass + login, prefix: "<base target='_blank'>")
        XCTAssertThrowsError(try inspect(page(["username","password"])))
        load(user + pass + login)
        browser.address = nil
        XCTAssertThrowsError(try inspect(page(["username","password"])))
    }

    func testVagueOrNonAuthenticatorChallengesAreNotSubmitted() throws {
        for cue in ["", "邮箱验证码", "短信", "恢复码", "付款验证器动态码"] {
            load(cue + "<input autocomplete=one-time-code name=otp><button>验证</button>")
            XCTAssertThrowsError(try inspect(page(["otp"])))
            XCTAssertEqual(browser.read("window.submits"), "0")
        }
    }

    func testMatchingPreselectedAccountIsRetained() throws {
        for fields in [["password"], ["username", "password"]] {
            load("<input readonly name=username value=tester>" + pass + login)
            try deliver(page(fields))
            XCTAssertEqual(browser.read("window.submits"), "1")
            load("<input readonly name=username value=someone-else>" + pass + login)
            XCTAssertThrowsError(try deliver(page(fields)))
            XCTAssertEqual(browser.read("window.submits"), "0")
            XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"), "0")
        }
    }

    func testReplacementDuringApprovalOrFocusAborts() throws {
        for change in ["document.querySelector('button').replaceWith(document.querySelector('button').cloneNode(true))",
                       "document.forms[0].action='/different'", "document.forms[0].method='get'",
                       "document.querySelector('button').disabled=true"] {
            load(user + pass + login)
            XCTAssertThrowsError(try deliver(page(["username","password"]), after: change))
            XCTAssertEqual(browser.read("window.submits"), "0")
            XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"), "0")
        }
        load(user + "<input name=password type=password onfocus='this.form.target=\"_blank\"'>" + login)
        XCTAssertThrowsError(try deliver(page(["username","password"])))
        XCTAssertEqual(browser.read("window.submits"), "0")
    }

    func testChangedMethodInSubmitHandlerIsNotAccepted() throws {
        load(user + pass + login)
        _ = browser.read("document.forms[0].addEventListener('submit', e => { e.target.method = 'get'; })")
        XCTAssertThrowsError(try deliver(page(["username", "password"])))
        XCTAssertEqual(browser.read("window.submits"), "1")
    }

    func testPageTriggeredSubmitIsNotRepeated() throws {
        load("<label>验证器动态码<input name=otp oninput='this.form.requestSubmit()' onchange='this.form.requestSubmit()'></label><button>验证</button>")
        try deliver(page(["otp"]))
        XCTAssertEqual(browser.read("window.submits"), "1")
    }
}
