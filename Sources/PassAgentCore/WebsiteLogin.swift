import Foundation

/// A single, explicitly authorized website login. No item name, username, password or
/// one-time code is accepted from the caller or included in the broker request.
public struct WebsiteLogin: Codable {
    public let vault: String
    public let site: WebOrigin
    public let session: String
    public let profile: String
    public let page: String?
    public let accountSelector: String?

    public init(vault: String, site: WebOrigin, session: String, profile: String,
                page: String? = nil, accountSelector: String? = nil) throws {
        self.vault = vault
        self.site = site
        self.session = session
        self.profile = profile
        self.page = page
        self.accountSelector = accountSelector
        try validate()
    }

    func validate() throws {
        guard TextRules.isSame(vault, "AI"), site.scheme == "https", (1...65535).contains(site.port),
              try WebOrigin(site.description) == site else {
            throw Failure(.scope, "自动登录仅接受指定 AI 库及完整 HTTPS 来源。")
        }
        try TextRules.name(session, "浏览器会话")
        try TextRules.name(profile, "浏览器配置")
        if let page { try TextRules.name(page, "标签页") }
        if let accountSelector { try TextRules.name(accountSelector, "账号选择器") }
    }

    var binding: String {
        Conversation.digest([vault, site.description, session, profile, page ?? "", accountSelector ?? ""].joined(separator: "\n"))
    }
}

/// The website workflow only polls for a read-only observation of the next step.
/// Each actual delivery independently checks the form and rechecks the pinned browser.
struct WebsiteTab {
    enum Stage: String {
        case username, password, credentials, otp, signedIn, waiting
        var slots: [String] {
            switch self {
            case .username: return ["username"]
            case .password: return ["password"]
            case .credentials: return ["username", "password"]
            case .otp: return ["otp"]
            case .signedIn, .waiting: return []
            }
        }
    }

    let request: WebsiteLogin
    private let browser: Browser
    private let service: Browser.Status
    let page: String

    private var selector: String {
        request.accountSelector ?? "[data-account], [data-testid=user-email], .user-name, .who"
    }

    init(_ request: WebsiteLogin, browser: Browser) throws {
        self.request = request
        self.browser = browser
        let status = try browser.status(profile: request.profile)
        service = status
        let tabs = try browser.tabs(of: request.session, status)
        guard let selected = request.page ?? (tabs.count == 1 ? tabs.keys.first : nil),
              !selected.isEmpty, let address = tabs[selected], try WebOrigin(address) == request.site else {
            throw Failure(.page, "无法唯一核对登录标签页和来源。")
        }
        page = selected
    }

    typealias Form = (page: LoginPage, visit: LoginPage.Visit, request: LoginPage.Request)

    func inspect(_ stage: Stage, username: String?) throws -> Form {
        var form = LoginPage.Request(session: request.session, site: request.site, slots: stage.slots)
        form.submitLogin = true
        form.page = page
        form.profile = request.profile
        if let username {
            form.accountSelector = selector
            form.accountText = username
        }
        let login = LoginPage(browser: browser, request: form)
        guard case .needsLogin(let visit) = try login.inspect(requireBrowserOrigin: true),
              visit.service == service, visit.page == page, visit.sendsTo == nil,
              visit.slots == stage.slots else { throw Failure(.page, "登录页面或浏览器已变化。") }
        return (login, visit, form)
    }

    /// Queries are read-only and return only a fixed state, never raw DOM, URL, or account text.
    func observe(after previous: Stage?, username: String?, check: () throws -> Void) throws -> Stage {
        let configuration = ["origin": request.site.description, "username": username ?? "", "selector": selector]
        let data = try JSONSerialization.data(withJSONObject: configuration)
        let script = #"""
        ((c) => {
          const state = (value) => JSON.stringify({ state: value });
          if (window !== window.top || location.origin !== c.origin) return state("invalid");
          if (document.readyState === 'loading') return state("waiting");
          const shown = (el) => {
            const box = el.getBoundingClientRect();
            if (box.width < 2 || box.height < 2 || box.right + scrollX <= 0 || box.bottom + scrollY <= 0) return false;
            for (let at = el; at; at = at.parentElement) {
              const style = getComputedStyle(at);
              if (style.visibility !== 'visible' || style.display === 'none' || Number(style.opacity) < .05) return false;
            }
            return true;
          };
          let labels;
          try { labels = [...document.querySelectorAll(c.selector)].filter(shown); }
          catch { return state('invalid'); }
          if (labels.length && (!c.username || !labels.every(el => el.innerText?.trim() === c.username &&
              !el.closest('form') && !el.matches('input,textarea,select,[contenteditable]')))) return state('invalid');
          const inputs = [...document.querySelectorAll('input')].filter(shown);
          const otp = el => el.autocomplete.split(/\s+/).includes('one-time-code') ||
            [el.id,el.name].some(x => /^(?:otp|totp|otp[-_]?code|totp[-_]?code|one[-_]?time[-_]?code)$/i.test(x));
          const codes = inputs.filter(otp);
          const passwords = inputs.filter(el => el.type === 'password' && !otp(el));
          const users = inputs.filter(el => !otp(el) && (el.type === 'email' ||
            (['text','tel'].includes(el.type) && /user|login|account|e-?mail|phone|mobile|账号|帐号|账户|用户|邮箱|手机/i.test(
              [el.autocomplete,el.name,el.id,el.placeholder,el.getAttribute('aria-label')].join(' ')))));
          if (codes.length > 1 || passwords.length > 1 || users.length > 1) return state('invalid');
          if (codes.length) return state(passwords.length ? 'invalid' : 'otp');
          if (passwords.length) return state(users.length ? 'credentials' : 'password');
          if (users.length) return state('username');
          if (labels.length && ![...document.querySelectorAll('form')].some(shown)) return state('signedIn');
          return state('waiting');
        })(\#(String(decoding: data, as: UTF8.self)))
        """#
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        repeat {
            try check()
            let tabs = try browser.tabs(of: request.session, service)
            guard let address = tabs[page], try WebOrigin(address) == request.site else {
                throw Failure(.page, "自动登录的浏览器来源发生变化。")
            }
            let report = try browser.evaluate(script, session: request.session, service, page: page)
            try check()
            guard let state = report.reply["state"] as? String, let stage = Stage(rawValue: state) else {
                throw Failure(.page, "无法核实登录步骤或页面账号。")
            }
            if stage != .waiting && stage != previous { return stage }
            Thread.sleep(forTimeInterval: 0.2)
        } while ContinuousClock.now < deadline
        throw Failure(.stopped, "等待下一登录步骤或账号确认超时，未重复提交。", cause: .timedOut)
    }
}
