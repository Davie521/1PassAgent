import Foundation

/// Fills one login page. Looks before it asks 1Password for anything, and looks again while filling.
public struct LoginPage {
    public enum Form: String, CaseIterable, Codable { case login, signup, change }

    public struct Request: Codable {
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
        public var expectedUsername: String?
        /// Reserved for a separately authorized login workflow. Ordinary fill never opts in.
        public var submitLogin = false

        public init(session: String, site: WebOrigin, slots: [String]) {
            self.session = session
            self.site = site
            self.slots = slots
        }
    }

    public enum Standing: Equatable {
        /// The expected account is signed in. No credential is needed.
        case signedIn
        /// A visible verification step, irrespective of whether the field can be filled.
        case challenge
        case needsLogin(Visit)
    }

    /// One tab at one moment.
    public struct Visit: Equatable {
        public let page: String
        let service: Browser.Status
        let frame: LoginFrame?
        public let frameBinding: LoginFrameBinding?
        let hasBrowserOrigin: Bool
        let mark: String
        let submitLogin: Bool
        public let slots: [String]
        /// Set when the form goes to another site.
        public let sendsTo: String?
    }

    private static let slotNames = [
        "username": "用户名", "email": "邮箱", "password": "密码",
        "new-password": "新密码", "confirm-password": "确认密码", "account": "账号", "otp": "动态验证码",
    ]

    private let browser: Browser
    private let request: Request
    private let frameSite: WebOrigin?

    public init(browser: Browser, request: Request, frameSite: WebOrigin? = nil) {
        self.browser = browser
        self.request = request
        self.frameSite = frameSite
    }

    private static func name(_ slot: Any?) -> String { slotNames[slot as? String ?? ""] ?? "输入框" }

    /// Never touches 1Password.
    public func inspect(markForFill: Bool = true, requireBrowserOrigin: Bool = false,
                        priorUsername: Bool = false) throws -> Standing {
        if let expected = request.expectedUsername { try TextRules.name(expected, "目标账号") }
        if request.form == .login, let expected = request.expectedUsername,
           let marker = request.accountText, marker != expected {
            throw Failure(.page, "页面账号标记与目标登录名不一致，未读取或填写。", cause: .failed)
        }
        let target = try frameSite.map { try LoginFrameTarget(outer: request.site, receiver: $0) }
        if target != nil {
            guard !request.submitLogin,
                  request.form == .login, request.slots == ["username", "password"],
                  request.profile?.isEmpty == false, request.page?.isEmpty == false,
                  request.selectors.isEmpty, request.accountSelector == nil, request.accountText == nil else {
                throw Failure(.scope, "嵌入框仅适用于指定 --profile 和 --page 的普通账密登录，不支持自定义选择器。")
            }
        }
        if request.submitLogin {
            guard request.form == .login, request.site.scheme == "https", request.profile?.isEmpty == false,
                  [["username"], ["password"], ["username", "password"], ["otp"]].contains(request.slots) else {
                throw Failure(.scope, "自动提交仅支持指定浏览器中的 HTTPS 登录步骤。")
            }
        }
        let status = try browser.status(profile: request.profile)
        let tabs = try browser.tabs(of: request.session, status)
        var frame: LoginFrame?
        if let target, let page = request.page {
            frame = try browser.loginFrame(session: request.session, status, page: page, address: tabs[page], target: target)
        }
        let mark = "__1passagent_" + TaskStore.randomHex(8)
        var configuration: [String: Any] = [
            "site": (frameSite ?? request.site).description,
            "embedded": frame != nil, "aliyunFrame": target?.isAliyun == true,
            "form": request.form.rawValue, "slots": request.slots,
            "selectors": request.selectors, "mark": mark, "markForFill": markForFill,
            "priorUsername": priorUsername,
            "submitLogin": request.submitLogin,
        ]
        configuration["accountSelector"] = request.accountSelector
        configuration["accountText"] = request.accountText
        if request.form == .login && !request.submitLogin {
            configuration["expectedUsername"] = request.expectedUsername
        }
        let (reply, page) = try browser.evaluate(
            PageScripts.probe(configuration), session: request.session, status, page: request.page, frame: frame)

        switch reply["state"] as? String {
        case "page": break
        case "other-site":
            // The page writes this report. Only a well-formed address may reach the output.
            let origin = (reply["origin"] as? String).flatMap { try? WebOrigin($0) }
            throw Failure(.page, "当前页面是 \(origin?.description ?? "其他网站")，不是 \(request.site)。没有访问 1Password。")
        case "bad-selector":
            throw Failure(.usage, "\(Self.name(reply["slot"]))的选择器写法有误。")
        case "account-mismatch":
            throw Failure(.page, "登录表单的账号与目标不符或无法确定，请核对目标账号。", cause: .failed)
        case "account-required":
            throw Failure(.page, "页面已有账号。只填密码时请先用 --expected-username 指定目标账号。", cause: .failed)
        case "account-unverified":
            throw Failure(.page, "页面没有可核实的预选账号。只填密码前请核对账号标记。", cause: .failed)
        default:
            throw Failure(.page, "无法检查页面，没有访问 1Password。")
        }
        // A page could make its own script lie, so compare with the address Chrome shows for this tab.
        if let address = tabs[page], (try? WebOrigin(address)) != request.site {
            throw Failure(.page, "浏览器显示的网址和 \(request.site) 不符，已停止。没有访问 1Password。")
        }
        if (requireBrowserOrigin || request.submitLogin) && tabs[page] == nil {
            throw Failure(.page, "无法独立确认浏览器中的登录页面。")
        }
        guard let hasForm = reply["hasForm"] as? Bool else {
            throw Failure(.page, "无法核实页面状态。")
        }
        switch reply["account"] as? String {
        case "absent" where request.slots == ["otp"]:
            throw Failure(.page, "无法核对验证码页面的目标账号，已停止。")
        case "mismatch":
            throw Failure(.page, "网站登录的不是指定账号，已停止。没有访问 1Password。", cause: .failed)
        case _ where reply["challenge"] as? Bool == true && request.form == .login && !request.slots.contains("otp"):
            return .challenge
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
        if frame != nil {
            guard reply["sendsTo"] == nil || reply["sendsTo"] is NSNull,
                  reply["slots"] as? [String] == request.slots else {
                throw Failure(.page, "嵌入登录框的字段或提交地址不符，已停止。")
            }
        }
        let sendsTo = try (reply["sendsTo"] as? String).map { address -> WebOrigin in
            guard let origin = try? WebOrigin(address) else {
                throw Failure(.page, "登录表单会把内容发送到不安全的地址，已停止。没有访问 1Password。")
            }
            return origin
        }
        if request.slots.contains("otp"), (sendsTo != nil && sendsTo != request.site || tabs[page] == nil ||
            request.site.scheme != "https" || reply["slots"] as? [String] != ["otp"]) {
            throw Failure(.page, "动态验证码要求核实同源 HTTPS 标签页和唯一验证码框。")
        }
        if request.submitLogin {
            guard sendsTo == nil, reply["slots"] as? [String] == request.slots, reply["ready"] as? Bool == true else {
                throw Failure(.page, "无法确认同源登录表单和唯一的提交按钮，未填写。")
            }
        }
        return .needsLogin(Visit(
            page: page, service: status, frame: frame,
            frameBinding: frame?.binding(session: request.session, profile: status.profile, page: page),
            hasBrowserOrigin: tabs[page] != nil, mark: mark, submitLogin: request.submitLogin,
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

    /// By default this only fills. A dedicated login must opt in at both inspection and delivery.
    /// A submitted result only reports an attempt. The caller must verify the resulting account.
    public func fill(_ values: [String: String], in visit: Visit, window: Range<TimeInterval>? = nil,
                     beforeSend: () throws -> Void = {}) throws {
        guard visit.submitLogin == request.submitLogin, frameSite == visit.frame?.target.receiver else {
            throw Failure(.scope, "登录步骤的填写或提交许可已变化。")
        }
        guard visit.sendsTo == nil else { throw Failure(.page, "表单提交目标与页面来源不同，未填写。") }
        if visit.hasBrowserOrigin || window != nil {
            let tabs = try browser.tabs(of: request.session, visit.service)
            guard let address = tabs[visit.page], (try? WebOrigin(address)) == request.site else {
                throw Failure(.page, "浏览器标签页或网址已变化，未发送填写内容。")
            }
            if let frame = visit.frame {
                guard request.page == visit.page, request.profile == visit.service.profile, window == nil,
                      try browser.loginFrame(session: request.session, visit.service, page: visit.page,
                                             address: address, target: frame.target) == frame else {
                    throw Failure(.page, "嵌入登录框已变化，未发送填写内容。")
                }
            }
        }
        if visit.slots.contains("otp") && window == nil { throw Failure(.scope, "缺少验证码有效期。") }
        var slots: [String: String] = [:]
        for slot in visit.slots {
            guard let field = field(for: slot), let value = values[field.rawValue] else {
                throw Failure(.page, "缺少\(Self.name(slot))，没有填写。")
            }
            slots[slot] = value
        }
        var configuration: [String: Any] = [
            "site": (frameSite ?? request.site).description, "embedded": visit.frame != nil,
            "aliyunFrame": visit.frame?.target.isAliyun == true, "mark": visit.mark,
            "values": slots, "submitLogin": request.submitLogin,
        ]
        if request.form == .login {
            let expected = request.expectedUsername ?? values["username"] ?? slots["email"]
            guard [slots["username"], slots["email"]].compactMap({ $0 }).allSatisfy({ $0 == expected }) else {
                throw Failure(.page, "待填写的登录账号与目标不一致，已停止。", cause: .failed)
            }
            configuration["expectedUsername"] = expected
        }
        if let window {
            configuration["from"] = window.lowerBound * 1000
            configuration["until"] = window.upperBound * 1000
        }
        let script = try PageScripts.fill(configuration)
        try beforeSend()
        if let window, !window.contains(Date().timeIntervalSince1970) {
            throw Failure(.stopped, "动态验证码临近过期或时间发生变化，没有填写。", cause: .timedOut)
        }
        let (reply, _) = try browser.evaluate(script, session: request.session, visit.service, page: visit.page,
                                              frame: visit.frame)
        if reply["state"] as? String == (request.submitLogin ? "submitted" : "filled") { return }
        let slot = Self.name(reply["slot"])
        switch reply["why"] as? String {
        case "uncertain": throw Failure(.page, "无法确认表单是否已提交，请核对登录状态，不要重复提交。")
        case "expired": throw Failure(.stopped, "验证码即将失效，已停止。", cause: .timedOut)
        case "other-site": throw Failure(.page, "页面跳转到了别的网站，没有填写。")
        case "page-changed": throw Failure(.page, "页面在填写前发生了变化，没有填写。请重新检查页面。")
        case "field-changed" where reply["slot"] == nil:
            throw Failure(.page, "登录表单或所选账号已变化，已停止填写。")
        case "field-changed": throw Failure(.page, "\(slot)输入框在填写前被移除或停用，没有填写。")
        case "field-type": throw Failure(.page, "\(slot)输入框的类型变了，内容会以明文显示，已清空并停止。")
        case "too-long": throw Failure(.page, "网站限制了\(slot)的长度，现有内容放不下，没有填写。")
        case "rejected": throw Failure(.page, "网站改动了填入的\(slot)，已清空并停止。")
        default: throw Failure(.page, "填写没有完成。请检查页面。")
        }
    }
}
