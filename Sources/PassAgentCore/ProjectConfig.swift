import Foundation

/// The part of fnox.toml that maps environment variables to 1Password references.
/// Anything beyond that is refused for the variables it affects, never guessed.
public struct ProjectConfig {
    private struct Provider { let vault: String?, account: String?, problem: String? }
    private struct Entry { let reference: SecretReference, account: String? }

    private var entries: [String: Entry] = [:]
    private var problems: [String: String] = [:]

    public var names: [String] { (Array(entries.keys) + Array(problems.keys)).sorted() }

    public init(toml: String) throws {
        var reader = TOMLReader(toml)
        let root = try reader.document()

        var providers: [String: Provider] = [:]
        for (name, value) in root["providers"]?.table ?? [:] {
            let table = value.table ?? [:]
            let type = table["type"]?.string ?? "未知类型"
            var problem = type == "1password" ? nil : "提供方“\(name)”是 \(type)，不是 1password"
            if table["token"] != nil { problem = "提供方“\(name)”自带令牌，请改用服务账户配置" }
            if table["vault"]?.isPlainText == false || table["account"]?.isPlainText == false {
                problem = "提供方“\(name)”的保险库和账户要直接写名称"
            }
            providers[name] = Provider(vault: table["vault"]?.string, account: table["account"]?.string, problem: problem)
        }
        let fallback = root["default_provider"]?.string ?? (providers.count == 1 ? providers.keys.first : nil)

        for (name, value) in root["secrets"]?.table ?? [:] {
            do {
                entries[name] = try Self.entry(value, providers: providers, fallback: fallback)
            } catch let failure as Failure {
                problems[name] = failure.message
            }
        }
    }

    private static func entry(_ value: TOMLValue, providers: [String: Provider], fallback: String?) throws -> Entry {
        let table = value.table ?? ["value": value]
        guard let text = table["value"]?.string else { throw Failure(.usage, "没有写 1Password 引用") }
        let name = table["provider"]?.string ?? fallback
        let provider = name.flatMap { providers[$0] }
        if text.hasPrefix("op://") {
            if let problem = provider?.problem { throw Failure(.usage, problem) }
            return Entry(reference: try SecretReference(text), account: provider?.account)
        }
        guard let provider else { throw Failure(.usage, "没有对应的 1password 提供方") }
        if let problem = provider.problem { throw Failure(.usage, problem) }
        guard let vault = provider.vault else { throw Failure(.usage, "提供方没有写明保险库") }
        var parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 1 { parts.append("password") }
        return Entry(reference: try SecretReference(parts: [vault] + parts), account: provider.account)
    }

    /// References for exactly these variables, plus the account they name.
    public func select(_ wanted: [String]) throws -> (references: [String: SecretReference], account: String?) {
        var references: [String: SecretReference] = [:]
        var accounts = Set<String?>()
        for name in wanted {
            if let problem = problems[name] { throw Failure(.usage, "变量 \(name) 不能使用：\(problem)。") }
            guard let entry = entries[name] else {
                throw Failure(.usage, "项目配置里没有变量 \(name)。只读取 [secrets]，不支持 profile 和 import。")
            }
            references[name] = entry.reference
            accounts.insert(entry.account)
        }
        guard accounts.count <= 1 else { throw Failure(.usage, "所选变量属于不同账户，请分开运行。") }
        return (references, accounts.first ?? nil)
    }
}

// MARK: - A small TOML reader

indirect enum TOMLValue: Equatable {
    case text(String), other(String), array([TOMLValue]), group([String: TOMLValue])

    var string: String? { if case .text(let value) = self { return value } else { return nil } }
    var table: [String: TOMLValue]? { if case .group(let value) = self { return value } else { return nil } }
    var isPlainText: Bool { string != nil }
}

struct TOMLReader {
    private let text: [Character]
    private var at = 0

    // Swift treats \r\n as one character. Normalise so line handling stays simple.
    init(_ source: String) { text = Array(source.replacingOccurrences(of: "\r\n", with: "\n")) }

    private var next: Character? { at < text.count ? text[at] : nil }

    private func problem(_ what: String) -> Failure {
        let line = text[..<min(at, text.count)].filter { $0 == "\n" }.count + 1
        return Failure(.usage, "项目配置第 \(line) 行：\(what)。")
    }

    private mutating func skip(newlines: Bool) {
        while let character = next {
            if character == "#" {
                while let inner = next, inner != "\n" { _ = inner; at += 1 }
            } else if character == " " || character == "\t" || (newlines && character == "\n") {
                at += 1
            } else {
                return
            }
        }
    }

    private mutating func take(_ character: Character) -> Bool {
        guard next == character else { return false }
        at += 1
        return true
    }

    mutating func document() throws -> [String: TOMLValue] {
        var root: [String: TOMLValue] = [:]
        var prefix: [String] = []
        while true {
            skip(newlines: true)
            guard next != nil else { return root }
            if take("[") {
                guard next != "[" else { throw problem("不支持表数组") }
                prefix = try key()
                guard take("]") else { throw problem("表名没有写完") }
                try insert(.group([:]), at: prefix, into: &root)
            } else {
                let path = try key()
                guard take("=") else { throw problem("缺少等号") }
                try insert(try value(), at: prefix + path, into: &root)
            }
            skip(newlines: false)
            guard next == nil || next == "\n" else { throw problem("行尾有多余内容") }
        }
    }

    private func insert(_ value: TOMLValue, at path: [String], into table: inout [String: TOMLValue]) throws {
        let name = path[0]
        if path.count > 1 {
            guard var inner = (table[name] ?? .group([:])).table else { throw problem("\(name) 重复定义") }
            try insert(value, at: Array(path.dropFirst()), into: &inner)
            table[name] = .group(inner)
        } else if value == .group([:]), table[name]?.table != nil {
            return
        } else {
            guard table[name] == nil else { throw problem("\(name) 重复定义") }
            table[name] = value
        }
    }

    private mutating func key() throws -> [String] {
        var path: [String] = []
        repeat {
            skip(newlines: false)
            if next == "\"" || next == "'" {
                path.append(try quoted())
            } else {
                var name = ""
                while let character = next,
                      character.isASCII, character.isLetter || character.isNumber || character == "_" || character == "-" {
                    name.append(character)
                    at += 1
                }
                guard !name.isEmpty else { throw problem("键名无效") }
                path.append(name)
            }
            skip(newlines: false)
        } while take(".")
        return path
    }

    private mutating func value() throws -> TOMLValue {
        skip(newlines: false)
        switch next {
        case "\"", "'":
            return .text(try quoted())
        case "{":
            at += 1
            var table: [String: TOMLValue] = [:]
            skip(newlines: true)
            while !take("}") {
                let path = try key()
                guard take("=") else { throw problem("缺少等号") }
                try insert(try value(), at: path, into: &table)
                skip(newlines: true)
                guard take(",") || next == "}" else { throw problem("内联表没有写完") }
                skip(newlines: true)
            }
            return .group(table)
        case "[":
            at += 1
            var list: [TOMLValue] = []
            skip(newlines: true)
            while !take("]") {
                list.append(try value())
                skip(newlines: true)
                guard take(",") || next == "]" else { throw problem("数组没有写完") }
                skip(newlines: true)
            }
            return .array(list)
        default:
            var token = ""
            while let character = next, !",]}#\n".contains(character) {
                token.append(character)
                at += 1
            }
            token = token.trimmingCharacters(in: .whitespaces)
            guard !token.isEmpty else { throw problem("缺少值") }
            return .other(token)
        }
    }

    private mutating func quoted() throws -> String {
        let quote = text[at]
        guard !(at + 2 < text.count && text[at + 1] == quote && text[at + 2] == quote) else {
            throw problem("不支持多行字符串")
        }
        at += 1
        var result = ""
        while let character = next, character != "\n" {
            at += 1
            if character == quote { return result }
            guard character == "\\", quote == "\"" else {
                result.append(character)
                continue
            }
            let escapes: [Character: Character] = ["n": "\n", "t": "\t", "r": "\r", "\"": "\"", "\\": "\\"]
            guard let code = next else { break }
            at += 1
            if let plain = escapes[code] {
                result.append(plain)
            } else if code == "u" || code == "U" {
                let length = code == "u" ? 4 : 8
                guard at + length <= text.count,
                      let number = UInt32(String(text[at..<at + length]), radix: 16),
                      let scalar = Unicode.Scalar(number) else { throw problem("转义字符无效") }
                result.unicodeScalars.append(scalar)
                at += length
            } else {
                throw problem("转义字符无效")
            }
        }
        throw problem("字符串没有写完")
    }
}
