import Foundation

/// Fills one login page. Looks before it asks 1Password for anything, and looks again while filling.
public struct LoginPage {
    public enum Form: String, CaseIterable { case login, signup, change }

    public struct Request {
        public var session: String
        public var site: WebOrigin
        public var form = Form.login
        /// Inputs to fill in a login form.
        public var slots: [String]
        public var profile: String?
        public var page: String?
        public var selectors: [String: String] = [:]
        public var accountSelector: String?
        public var accountText: String?

        public init(session: String, site: WebOrigin, slots: [String]) {
            self.session = session
            self.site = site
            self.slots = slots
        }
    }

    public enum Standing: Equatable {
        /// The expected account is signed in. No credential is needed.
        case signedIn
        case needsLogin(Visit)
    }

    /// One tab at one moment.
    public struct Visit: Equatable {
        public let page: String
        let service: Browser.Status
        let path: String
        let mark: String
        public let slots: [String]
        /// Set when the form goes to another site.
        public let sendsTo: String?
    }

    private static let slotNames = [
        "username": "用户名", "email": "邮箱", "password": "密码",
        "new-password": "新密码", "confirm-password": "确认密码", "account": "账号",
    ]

    private let browser: Browser
    private let request: Request

    public init(browser: Browser, request: Request) {
        self.browser = browser
        self.request = request
    }

    private static func name(_ slot: Any?) -> String { slotNames[slot as? String ?? ""] ?? "输入框" }

    /// Never touches 1Password.
    public func inspect() throws -> Standing {
        let status = try browser.status(profile: request.profile)
        let tabs = try browser.tabs(of: request.session, status)
        let mark = "__1passagent_" + TaskStore.randomHex(8)
        var configuration: [String: Any] = [
            "site": request.site.description, "form": request.form.rawValue, "slots": request.slots,
            "selectors": request.selectors, "mark": mark,
        ]
        configuration["accountSelector"] = request.accountSelector
        configuration["accountText"] = request.accountText
        let (reply, page) = try browser.evaluate(
            PageScripts.probe(configuration), session: request.session, status, page: request.page)

        switch reply["state"] as? String {
        case "page": break
        case "other-site":
            // The page writes this report. Only a well-formed address may reach the output.
            let origin = (reply["origin"] as? String).flatMap { try? WebOrigin($0) }
            throw Failure(.page, "当前页面是 \(origin?.description ?? "其他网站")，不是 \(request.site)。没有访问 1Password。")
        case "bad-selector":
            throw Failure(.usage, "\(Self.name(reply["slot"]))的选择器写法有误。")
        default:
            throw Failure(.page, "无法检查页面，没有访问 1Password。")
        }
        // A page could make its own script lie, so compare with the address Chrome shows for this tab.
        if let address = tabs[page], (try? WebOrigin(address)) != request.site {
            throw Failure(.page, "浏览器显示的网址和 \(request.site) 不符，已停止。没有访问 1Password。")
        }
        let hasForm = reply["hasForm"] as? Bool ?? false
        switch reply["account"] as? String {
        case "mismatch":
            throw Failure(.page, "网站登录的不是指定账号，已停止。没有访问 1Password。")
        case "match" where !hasForm:
            return .signedIn
        default:
            guard hasForm else {
                throw Failure(.page, "页面上没有登录框，也无法确认当前账号，已停止。没有访问 1Password。"
                    + "可以用 --account-selector 和 --account-text 指明账号显示在哪里。")
            }
        }
        if let problem = (reply["problems"] as? [[String: Any]])?.first {
            throw Self.failure(problem["why"] as? String, Self.name(problem["slot"]))
        }
        let sendsTo = try (reply["sendsTo"] as? String).map { address -> WebOrigin in
            guard let origin = try? WebOrigin(address) else {
                throw Failure(.page, "登录表单会把内容发送到不安全的地址，已停止。没有访问 1Password。")
            }
            return origin
        }
        return .needsLogin(Visit(
            page: page, service: status, path: reply["path"] as? String ?? "", mark: mark,
            slots: (reply["slots"] as? [String] ?? []).filter { Self.slotNames[$0] != nil && $0 != "account" },
            sendsTo: sendsTo == request.site ? nil : sendsTo?.description))
    }

    private static func failure(_ why: String?, _ slot: String) -> Failure {
        switch why {
        case "missing": return Failure(.page, "页面上没有找到\(slot)输入框。请用选择器指明，或先进入登录页。")
        case "ambiguous": return Failure(.page, "有多个输入框都像\(slot)，没有猜测。请用选择器指明。")
        case "wrong-type": return Failure(.page, "指定的\(slot)输入框类型不符，没有填写。")
        case "hidden": return Failure(.page, "指定的\(slot)输入框不可见或不可用，没有填写。")
        case "bad-selector": return Failure(.usage, "\(slot)的选择器写法有误。")
        default: return Failure(.page, "页面检查没有通过，没有填写。")
        }
    }

    /// Item fields needed for the inputs that were found. A new account uses the saved password. A password
    /// change uses the one waiting to be activated.
    public func fields(for visit: Visit) -> [LoginField] {
        var seen = Set<LoginField>()
        return visit.slots.compactMap(field(for:)).filter { seen.insert($0).inserted }
    }

    private func field(for slot: String) -> LoginField? {
        switch slot {
        case "new-password", "confirm-password": return request.form == .change ? .newPassword : .password
        default: return LoginField(rawValue: slot)
        }
    }

    /// Fills without submitting. The outer agent submits, and only when the user allowed signing in.
    public func fill(_ values: [String: String], in visit: Visit) throws {
        var slots: [String: String] = [:]
        for slot in visit.slots {
            guard let field = field(for: slot), let value = values[field.rawValue] else {
                throw Failure(.page, "缺少\(Self.name(slot))，没有填写。")
            }
            slots[slot] = value
        }
        let script = try PageScripts.fill([
            "site": request.site.description, "path": visit.path, "mark": visit.mark, "values": slots,
        ])
        let (reply, _) = try browser.evaluate(script, session: request.session, visit.service, page: visit.page)
        if reply["state"] as? String == "filled" { return }
        let slot = Self.name(reply["slot"])
        switch reply["why"] as? String {
        case "other-site": throw Failure(.page, "页面跳转到了别的网站，没有填写。")
        case "page-changed": throw Failure(.page, "页面在填写前发生了变化，没有填写。请重新检查页面。")
        case "field-changed": throw Failure(.page, "\(slot)输入框在填写前被移除或停用，没有填写。")
        case "field-type": throw Failure(.page, "\(slot)输入框的类型变了，内容会以明文显示，已清空并停止。")
        case "too-long": throw Failure(.page, "网站限制了\(slot)的长度，现有内容放不下，没有填写。")
        case "rejected": throw Failure(.page, "网站改动了填入的\(slot)，已清空并停止。")
        default: throw Failure(.page, "填写没有完成。请检查页面。")
        }
    }
}
