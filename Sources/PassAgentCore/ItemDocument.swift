import Foundation

/// What `fill` can ask of a login item.
public enum LoginField: String, Codable, CaseIterable {
    case username, email, password, otp
    case newPassword = "new-password"

    public var isSecret: Bool { self == .password || self == .newPassword || self == .otp }

    var label: String {
        switch self {
        case .otp: return "动态验证码"
        case .username: return "用户名"
        case .email: return "邮箱"
        case .password: return "密码"
        case .newPassword: return "待启用的新密码"
        }
    }
}

/// One item as `op item get --format json` prints it. Unknown keys are kept, so an edit writes back
/// everything it did not change.
struct ItemDocument {
    /// A new password waits here until the website has accepted it.
    static let stagingSection = "1PassAgent"
    static let stagingField = "pending-password"

    private(set) var root: [String: Any]
    private(set) var touched = Set<String>()

    init(_ data: Data) throws {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], root["id"] is String else {
            throw Failure(.unavailable, "1Password CLI 返回了无法识别的内容。", cause: .failed)
        }
        self.root = root
    }

    var id: String { root["id"] as? String ?? "" }
    var title: String { root["title"] as? String ?? "" }
    var version: Int? { root["version"] as? Int }
    var category: String { root["category"] as? String ?? "" }
    private var fields: [[String: Any]] { root["fields"] as? [[String: Any]] ?? [] }

    var links: [String] { (root["urls"] as? [[String: Any]] ?? []).compactMap { $0["href"] as? String } }

    /// Whether the item leads to this address. A final slash makes no difference.
    func leads(to url: String) -> Bool {
        func plain(_ text: String) -> String { text.hasSuffix("/") ? String(text.dropLast()) : text }
        return links.contains { plain($0) == plain(url) }
    }

    var sites: Set<WebOrigin> { Set(links.compactMap { try? WebOrigin($0, assumingHTTPS: true) }) }

    // MARK: Reading

    private static func text(_ field: [String: Any], _ key: String) -> String { field[key] as? String ?? "" }

    private static func same(_ left: String, _ right: String) -> Bool { TextRules.isSame(left, right) }

    private static func section(_ field: [String: Any]) -> (id: String, label: String)? {
        (field["section"] as? [String: Any]).map { (text($0, "id"), text($0, "label")) }
    }

    /// Indexes of the fields with this name or id. Without a section, built-in fields win.
    private func matches(_ name: String, in section: String?) -> [Int] {
        let named = fields.indices.filter { Self.same(Self.text(fields[$0], "label"), name) || Self.text(fields[$0], "id") == name }
        if let section {
            return named.filter { index in
                Self.section(fields[index]).map { Self.same($0.label, section) || $0.id == section } ?? false
            }
        }
        let plain = named.filter { Self.section(fields[$0]) == nil }
        return plain.count == 1 ? plain : named
    }

    private func only(_ indexes: [Int], _ what: String) throws -> Int {
        guard let index = indexes.first else { throw Failure(.conflict, "条目里没有\(what)。", cause: .failed) }
        guard indexes.count == 1 else { throw Failure(.conflict, "条目里有多个\(what)，请写明分区或字段编号。", cause: .failed) }
        return index
    }

    /// An empty value, a one-time-password seed or the CLI's own placeholder is never passed on.
    static func deliverable(_ value: String?, _ what: String) throws -> String {
        guard let value, !value.isEmpty else { throw Failure(.conflict, "\(what)是空的，没有继续。", cause: .failed) }
        guard !value.lowercased().contains("otpauth:") else { throw Failure(.usage, "\(what)是动态验证码，不能作为普通字段读取。", cause: .failed) }
        guard !(value.hasPrefix("[use ") && value.hasSuffix("to reveal]")) else {
            throw Failure(.unavailable, "1Password CLI 没有返回\(what)的内容，请更新 CLI。", cause: .failed)
        }
        return value
    }

    private func value(at index: Int, _ what: String) throws -> String {
        let type = Self.text(fields[index], "type").uppercased()
        guard !type.isEmpty else { throw Failure(.scope, "无法核对字段类型。", cause: .failed) }
        guard !["OTP", "TOTP", "ONE_TIME_PASSWORD"].contains(type) else {
            throw Failure(.usage, "\(what)是动态验证码，不能作为普通字段读取。", cause: .failed)
        }
        return try Self.deliverable(fields[index]["value"] as? String, what)
    }

    func value(of reference: SecretReference) throws -> String {
        let what = "字段“\(reference.field)”"
        return try value(at: try only(matches(reference.field, in: reference.section), what), what)
    }

    func value(of field: LoginField) throws -> String {
        let indexes: [Int]
        switch field {
        case .otp: throw Failure(.scope, "动态验证码只能在专用登录流程中填写。")
        case .username:
            let marked = fields.indices.filter { Self.text(fields[$0], "purpose") == "USERNAME" }
            indexes = marked.isEmpty ? matches("username", in: nil) : marked
        case .password:
            let marked = fields.indices.filter { Self.text(fields[$0], "purpose") == "PASSWORD" }
            indexes = marked.isEmpty ? matches("password", in: nil) : marked
        case .email:
            let named = matches("email", in: nil) + matches("邮箱", in: nil)
            indexes = named.isEmpty ? fields.indices.filter { Self.text(fields[$0], "type") == "EMAIL" } : named
        case .newPassword:
            indexes = matches(Self.stagingField, in: Self.stagingSection)
        }
        return try value(at: try only(indexes, field.label), field.label)
    }

    // MARK: Editing

    /// Returns the section the field is in.
    @discardableResult
    mutating func set(_ name: String, in section: String?, to value: String, concealed: Bool, allowsNew: Bool) throws -> String? {
        let found = matches(name, in: section)
        if found.isEmpty, allowsNew {
            var field: [String: Any] = [
                "id": UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""),
                "label": name, "type": concealed ? "CONCEALED" : "STRING", "value": value,
            ]
            if let section { field["section"] = addSection(section) }
            root["fields"] = fields + [field]
            touched.insert(Self.text(field, "id"))
            return section
        }
        let index = try only(found, "字段“\(name)”")
        let type = Self.text(fields[index], "type")
        guard !["OTP", "TOTP", "ONE_TIME_PASSWORD"].contains(type.uppercased()), !concealed || type == "CONCEALED" else {
            throw Failure(.scope, "不能修改动态验证码，或向非隐藏字段写入秘密。")
        }
        guard concealed || type != "CONCEALED" else {
            throw Failure(.usage, "“\(name)”是隐藏字段，新值要从标准输入传入，不能写在命令行里。")
        }
        update(index, to: value)
        return Self.section(fields[index]).map(\.label).flatMap { $0.isEmpty ? nil : $0 } ?? section
    }

    mutating func setPassword(_ value: String) throws {
        let marked = fields.indices.filter { Self.text(fields[$0], "purpose") == "PASSWORD" }
        let index = try only(marked.isEmpty ? matches("password", in: nil) : marked, "密码")
        guard Self.text(fields[index], "type") == "CONCEALED" else { throw Failure(.scope, "密码字段未隐藏。") }
        update(index, to: value)
    }

    private mutating func update(_ index: Int, to value: String) {
        var all = fields
        all[index]["value"] = value
        // These describe the previous value.
        all[index]["entropy"] = nil
        all[index]["password_details"] = nil
        root["fields"] = all
        touched.insert(Self.text(all[index], "id"))
    }

    private mutating func addSection(_ label: String) -> [String: Any] {
        var sections = root["sections"] as? [[String: Any]] ?? []
        if let known = sections.first(where: { Self.same(Self.text($0, "label"), label) }) { return known }
        let section = ["id": label.lowercased(), "label": label]
        sections.append(section)
        root["sections"] = sections
        return section
    }

    var hasStagedPassword: Bool { !matches(Self.stagingField, in: Self.stagingSection).isEmpty }

    func encoded() throws -> Data { try JSONSerialization.data(withJSONObject: root) }

    var stagedFieldIDs: Set<String> {
        Set(matches(Self.stagingField, in: Self.stagingSection).map { Self.text(fields[$0], "id") })
    }

    /// Compare the item 1Password reports after a write with the one read before it.
    func keepsOtherFields(of before: ItemDocument, except changed: Set<String>) -> Bool {
        let now = Dictionary(fields.map { (Self.text($0, "id"), Self.text($0, "value")) }, uniquingKeysWith: { first, _ in first })
        return before.fields.allSatisfy { field in
            let id = Self.text(field, "id")
            return changed.contains(id) || now[id] == Self.text(field, "value")
        }
    }

    /// Whether these fields now hold what `wanted` says. A field the CLI created itself has another id.
    func has(_ ids: Set<String>, as wanted: ItemDocument) -> Bool {
        // 1Password stores dates and addresses in a form of its own, so those cannot be compared as text.
        let reformatted: Set<String> = ["DATE", "MONTH_YEAR", "ADDRESS"]
        return wanted.fields.filter { ids.contains(Self.text($0, "id")) && !reformatted.contains(Self.text($0, "type")) }.allSatisfy { field in
            let twin = fields.first { Self.text($0, "id") == Self.text(field, "id") } ?? fields.first {
                Self.same(Self.text($0, "label"), Self.text(field, "label"))
                    && Self.same(Self.section($0)?.label ?? "", Self.section(field)?.label ?? "")
            }
            return twin.map {
                Self.text($0, "value").utf8.elementsEqual(Self.text(field, "value").utf8)
                    && (Self.text(field, "type") != "CONCEALED" || Self.text($0, "type") == "CONCEALED")
            } ?? false
        }
    }

    // MARK: New items

    func confirmsCreation(_ item: NewItem, secret: String) -> Bool {
        guard let vault = root["vault"] as? [String: Any],
              vault["id"] as? String == item.vault || (!TextRules.isID(item.vault) && TextRules.isSame(vault["name"] as? String ?? "", item.vault)) else {
            return false
        }
        func matches(_ id: String, _ value: String?, hidden: Bool = false) -> Bool {
            guard let value else { return true }
            let found = fields.filter { Self.text($0, "id") == id }
            return found.count == 1 && (!hidden || Self.text(found[0], "type") == "CONCEALED")
                && Self.text(found[0], "value").utf8.elementsEqual(value.utf8)
        }
        return matches(item.kind == .login ? "password" : "credential", secret, hidden: true)
            && matches("username", item.username) && (item.kind != .api || matches("hostname", item.hostname))
    }


    /// Secret values travel in this document over standard input. Title and website are plain options.
    static func new(_ kind: NewItem.Kind, username: String?, hostname: String?, secret: String?) throws -> Data {
        var fields: [[String: Any]] = []
        func add(_ id: String, _ type: String, _ value: String?, purpose: String? = nil) {
            guard let value else { return }
            var field = ["id": id, "type": type, "label": id, "value": value]
            field["purpose"] = purpose
            fields.append(field)
        }
        switch kind {
        case .login:
            add("username", "STRING", username, purpose: "USERNAME")
            add("password", "CONCEALED", secret, purpose: "PASSWORD")
        case .api:
            add("username", "STRING", username)
            add("credential", "CONCEALED", secret)
            add("hostname", "STRING", hostname)
        }
        let category = kind == .login ? "LOGIN" : "API_CREDENTIAL"
        return try JSONSerialization.data(withJSONObject: ["category": category, "fields": fields])
    }
}
