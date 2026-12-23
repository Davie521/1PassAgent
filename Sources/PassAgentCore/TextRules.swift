import Foundation

/// Rules for text that reaches the screen, a command line or a file name.
enum TextRules {
    /// 1Password ignores case in names, so a different spelling is still the same vault or field.
    static func isSame(_ left: String, _ right: String) -> Bool {
        left.compare(right, options: .caseInsensitive) == .orderedSame
    }

    /// Vaults and items also have a 26-character id. Offline, nothing tells which name belongs to it.
    static func isID(_ text: String) -> Bool {
        text.count == 26 && text.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) }
    }

    /// No line breaks, control characters or bidirectional overrides.
    static func isSingleVisibleLine(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator:
                return false
            default:
                return true
            }
        }
    }

    /// Names are passed to the CLI as arguments, so a leading dash would turn into an option.
    @discardableResult
    static func name(_ text: String, _ what: String) throws -> String {
        guard !text.isEmpty, text.count <= 200,
              text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.hasPrefix("-"), isSingleVisibleLine(text) else {
            throw Failure(.usage, "\(what)的名称无效。请用完整名称或条目编号，不能为空、换行或以短横线开头。")
        }
        return text
    }
}

extension TextRules {
    /// Field and section names end up in `section.field[type]=value`, where brackets are commands such as
    /// [delete]. The CLI has no way to escape them.
    static func fieldName(_ text: String, _ what: String) throws {
        try name(text, what)
        guard !text.contains("["), !text.contains("]") else {
            throw Failure(.usage, "\(what)的名称里不能有方括号。请在 1Password 应用里修改这个字段。")
        }
    }
}

/// One Chinese line that tells the user which service, which action and why.
public enum Purpose {
    public static let limit = 54

    public static func validate(_ text: String?) throws -> String {
        let reason = (text ?? "").trimmingCharacters(in: .whitespaces)
        guard (1...limit).contains(reason.count), TextRules.isSingleVisibleLine(reason),
              reason.unicodeScalars.contains(where: \.properties.isIdeographic) else {
            throw Failure(.usage, "请用 --reason 写一行中文用途，说明服务、动作和原因，1 到 \(limit) 个字。")
        }
        guard !containsToken(reason) else {
            throw Failure(.usage, "用途里有一段很长的字母数字，像是密钥。请删掉后重试。")
        }
        return reason
    }

    private static func containsToken(_ text: String) -> Bool {
        var run = 0
        for scalar in text.unicodeScalars {
            let tokenLike = scalar.isASCII && (scalar.properties.isAlphabetic
                || scalar.properties.numericType != nil || "_-+/=".unicodeScalars.contains(scalar))
            run = tokenLike ? run + 1 : 0
            if run >= 20 { return true }
        }
        return false
    }
}
