import PassAgentCore

/// `--name value`, `--name=value`, flags, and a program after `--`. Unknown options are errors.
struct Arguments {
    private static let secretOptions: Set<String> = ["password", "secret", "token", "credential", "api-key", "otp", "value"]

    private var values: [String: [String]] = [:]
    private var flags = Set<String>()
    private(set) var words: [String] = []
    private(set) var program: [String] = []

    init(
        _ raw: [String], options: Set<String> = [], repeatable: Set<String> = [], flags known: Set<String> = [],
        words limit: Int = 0, takesProgram: Bool = false
    ) throws {
        var rest = raw[...]
        while let word = rest.popFirst() {
            if word == "--" {
                guard takesProgram else { throw Failure(.usage, "这个命令后面不接程序。") }
                program = Array(rest)
                break
            }
            guard word.hasPrefix("--") else {
                guard words.count < limit else { throw Failure(.usage, "多余的内容：\(word)。") }
                words.append(word)
                continue
            }
            let parts = word.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let name = parts[0]
            if known.contains(name) {
                guard parts.count == 1 else { throw Failure(.usage, "--\(name) 不需要值。") }
                flags.insert(name)
            } else if options.contains(name) || repeatable.contains(name) {
                guard let value = parts.count == 2 ? parts[1] : rest.popFirst(), !value.isEmpty else {
                    throw Failure(.usage, "--\(name) 缺少值。")
                }
                guard values[name] == nil || repeatable.contains(name) else { throw Failure(.usage, "--\(name) 写了两次。") }
                values[name, default: []].append(value)
            } else if Self.secretOptions.contains(name) {
                throw Failure(.usage, "不要把密码或令牌写进命令行。用 --generate-password 在本机生成，或用 --secret-stdin 从管道读取。")
            } else {
                throw Failure(.usage, "不认识的选项 --\(name)。")
            }
        }
    }

    subscript(name: String) -> String? { values[name]?.first }

    func all(_ name: String) -> [String] { values[name] ?? [] }

    func has(_ flag: String) -> Bool { flags.contains(flag) }

    func required(_ name: String, _ what: String) throws -> String {
        guard let value = self[name] else { throw Failure(.usage, "请用 --\(name) 写明\(what)。") }
        return value
    }
}
