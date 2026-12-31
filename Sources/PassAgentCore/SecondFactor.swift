import Foundation

/// No local TOTP computation. Extract only the format needed for length and expiry checks.
struct OTPFormat: Equatable {
    let digits: Int
    let period: TimeInterval

    init(_ document: ItemDocument) throws {
        let fields = (document.root["fields"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "OTP" }
        let unsupported = Failure(.scope, "需要唯一、可核对周期和位数的 TOTP 字段。已停止。", cause: .failed)
        guard fields.count == 1, let value = fields[0]["value"] as? String,
              let uri = URLComponents(string: value), uri.scheme == "otpauth", uri.host == "totp",
              uri.user == nil, uri.password == nil, uri.port == nil, uri.fragment == nil else { throw unsupported }
        func option(_ name: String, default fallback: String) throws -> String {
            let matches = (uri.queryItems ?? []).filter { $0.name.lowercased() == name }
            if matches.isEmpty { return fallback }
            guard matches.count == 1, let value = matches[0].value else { throw unsupported }
            return value
        }
        guard try !option("secret", default: "").isEmpty,
              let length = Int(try option("digits", default: "6")), [6, 8].contains(length),
              let seconds = Int(try option("period", default: "30")), [30, 60].contains(seconds) else { throw unsupported }
        digits = length
        period = TimeInterval(seconds)
    }

    func parse(_ output: Data) throws -> String {
        var bytes = output
        if bytes.last == 10 { bytes.removeLast() }
        guard bytes.count == digits, bytes.allSatisfy({ (48...57).contains($0) }) else {
            throw Failure(.unavailable, "动态验证码格式不符，没有填写。", cause: .failed)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Wait *before* asking op. Never refresh a code or repeat an authorization.
    func window(now: () -> TimeInterval = { Date().timeIntervalSince1970 },
                sleep: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
                check: () throws -> Void) throws -> Range<TimeInterval> {
        let start = now()
        let boundary = (floor(start / period) + 1) * period
        let wait = boundary - start < 10
        for _ in 0..<120 {
            try check()
            let current = now()
            if !wait || current >= boundary {
                let end = wait ? boundary + period : boundary
                guard current >= start, end - current >= 10 else { break }
                return current..<(end - 5)
            }
            sleep(0.1)
        }
        throw Failure(.stopped, "系统时间变化或等待验证码超时。", cause: .timedOut)
    }
}

/// Only accessed by the broker's serial worker. The durable flag prevents resuming after a restart.
/// Never retain a password, seed, code, or complete item between steps.
final class SecondFactor {
    private struct Target: Equatable {
        let service: Browser.Status
        let session, page: String
    }
    private var target: Target?
    private var itemID: String?
    private var version: Int?
    private var passwordAt: ContinuousClock.Instant?
    private var finished = false
    /// Only a successful preceding username step can identify a password
    /// page without an account marker. begin() rechecks the tab and session.
    var hasPriorUsername: Bool { target != nil && itemID != nil && passwordAt == nil && !finished }
    private let store: TaskStore
    private let record: TaskRecord

    init(store: TaskStore, record: TaskRecord) {
        self.store = store
        self.record = record
    }

    func begin(_ job: LoginJob, request: LoginPage.Request, visit: LoginPage.Visit) throws {
        let current = Target(service: visit.service, session: request.session, page: visit.page)
        let wrong = Failure(.scope, "动态验证码登录步骤、页面或任务状态不符，未继续。", cause: .failed)
        guard !finished, visit.sendsTo == nil, visit.slots == request.slots,
              !visit.page.isEmpty, job.page == nil || visit.page == job.page,
              visit.service.profile == request.profile else { throw wrong }
        if let target {
            guard target == current else { throw wrong }
            if let passwordAt {
                guard job.fields == [.otp], passwordAt.duration(to: .now) < .seconds(180) else { throw wrong }
                finished = true
            } else {
                guard job.fields == [.password] else { throw wrong }
            }
        } else {
            guard job.fields != [.otp] else { throw wrong }
            var claimed = false
            try store.update(record.id) {
                if $0.state == .active && !$0.isExpired && $0.otpStarted != true {
                    $0.otpStarted = true
                    claimed = true
                }
            }
            guard claimed else { throw wrong }
            target = current
        }
    }

    func validate(_ document: ItemDocument, for job: LoginJob) throws {
        guard document.category == "LOGIN", TextRules.isID(document.id), let revision = document.version,
              document.id == job.item || (!TextRules.isID(job.item) && document.title == job.item),
              itemID == nil || itemID == document.id, version == nil || version == revision,
              document.sites.contains(job.site), try document.value(of: .username) == job.expectedUsername else {
            throw Failure(.page, "登录条目、版本、账号或网站不匹配，已停止。", cause: .failed)
        }
        itemID = document.id
        version = revision
    }

    func passwordFilled() { passwordAt = .now }

    func checkTime() throws {
        if let passwordAt, passwordAt.duration(to: .now) >= .seconds(180) {
            throw Failure(.stopped, "登录第二步已超时。", cause: .timedOut)
        }
    }
}
