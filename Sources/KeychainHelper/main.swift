// Derived in part from op-why (MIT, see LICENSES/op-why.txt).
// Keeps service account tokens in the login keychain and hands them only to the genuine 1Password CLI,
// only for reads. It never prints a token.
import Foundation
import LocalAuthentication
import OpSignature
import Security

private let service = "io.github.davie521.1passagent.service-account"

func fail(_ text: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data(("1passagent-keychain：" + text + "\n").utf8))
    exit(code)
}

func key(_ name: String, in service: String = service) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
     kSecAttrAccount as String: name, kSecAttrSynchronizable as String: false]
}

func add(_ name: String, _ data: Data, in service: String = service) -> Bool {
    var item = key(name, in: service)
    item[kSecAttrLabel as String] = "1PassAgent 服务账户 \(name)"
    item[kSecValueData as String] = data
    return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
}

/// The login keychain ignores `interactionNotAllowed` and asks anyway when a different program made the item.
/// Its own switch works, but is deprecated without a replacement. The protocol keeps that warning out of builds.
private protocol DialogSwitch { static func turnOff() -> Bool }

private enum LoginKeychain: DialogSwitch {
    @available(macOS, deprecated: 10.10)
    static func turnOff() -> Bool {
        var isAllowed = DarwinBoolean(true)
        return SecKeychainSetUserInteractionAllowed(false) == errSecSuccess
            && SecKeychainGetUserInteractionAllowed(&isAllowed) == errSecSuccess && !isAllowed.boolValue
    }
}

private let dialogs: DialogSwitch.Type = LoginKeychain.self

/// Fails instead of asking when macOS would want the user to confirm or to unlock the keychain.
func lookup(_ name: String, data: Bool, in service: String = service) -> (OSStatus, Data?) {
    guard dialogs.turnOff() else { return (errSecInteractionNotAllowed, nil) }
    var query = key(name, in: service)
    let context = LAContext()
    context.interactionNotAllowed = true
    query[kSecUseAuthenticationContext as String] = context
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    query[(data ? kSecReturnData : kSecReturnAttributes) as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    return (status, data ? result as? Data : nil)
}

/// Exact read operations used by JobRunner. Never allow unscoped enumeration.
func isRead(_ arguments: [String]) -> Bool {
    if arguments.count == 6, arguments.prefix(2) == ["item", "get"], arguments[3] == "--vault",
       arguments[5] == "--otp" {
        return arguments[2].utf8.count == 26 && arguments[2].utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
            && !arguments[4].isEmpty && !arguments[4].hasPrefix("-")
    }
    let isNamed = { (text: String) in !text.isEmpty && !text.hasPrefix("-") }
    if arguments.count == 5, arguments.prefix(2) == ["vault", "get"], arguments.suffix(2) == ["--format","json"] {
        return arguments[2].count == 26 && arguments[2].allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) }
    }
    if arguments.count == 6 && arguments.prefix(3) == ["item", "list", "--vault"] {
        return isNamed(arguments[3]) && arguments.suffix(2) == ["--format", "json"]
    }
    if arguments.count == 8 && arguments.prefix(3) == ["item", "list", "--vault"] {
        return isNamed(arguments[3]) && arguments.suffix(4) == ["--categories", "Login", "--format", "json"]
    }
    return arguments.count == 7 && arguments[0...1] == ["item", "get"] && isNamed(arguments[2])
        && arguments[3] == "--vault" && isNamed(arguments[4]) && arguments[5...6] == ["--format", "json"]
}

func isToken(_ data: Data) -> Bool {
    (32...16384).contains(data.count) && data.starts(with: "ops_".utf8) && data.allSatisfy { (33...126).contains($0) }
}

func run(_ name: String, _ op: String, _ arguments: [String]) -> Never {
    guard isRead(arguments) else { fail("只允许读取指定的保险库。") }
    guard OpSignature.locations.contains(op), OpSignature.isGenuine(op) else { fail("\(op) 不是官方签名的 1Password CLI。") }
    let (status, data) = lookup(name, data: true)
    guard status == errSecSuccess, let data, isToken(data), let token = String(data: data, encoding: .utf8) else {
        fail(status == errSecItemNotFound ? "钥匙串里没有这个令牌。" : "钥匙串没有交出这个令牌。")
    }
    let environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8", "HOME=" + NSHomeDirectory(),
                       "OP_INJECT_NO_WARNING=true", "OP_CACHE=false", "OP_SERVICE_ACCOUNT_TOKEN=" + token]
    var argv = ([op] + arguments).map { strdup($0) } + [nil]
    var envp = environment.map { strdup($0) } + [nil]
    execve(op, &argv, &envp)
    fail("无法启动 1Password CLI。")
}

func selfTest() -> Bool {
    let test = service + ".test." + UUID().uuidString
    let marker = Data("not a secret".utf8)
    guard add("test", marker, in: test) else { return false }
    let found = lookup("test", data: true, in: test)
    let removed = SecItemDelete(key("test", in: test) as CFDictionary) == errSecSuccess
    return found.0 == errSecSuccess && found.1 == marker && removed
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch (arguments.first, arguments.count) {
case ("--present", 2):
    // 3: no such token. 4: it is there, but macOS does not let this program read it.
    let status = lookup(arguments[1], data: true).0
    exit(status == errSecSuccess ? 0 : status == errSecItemNotFound ? 3 : 4)
case ("--store", 2):
    guard isatty(STDIN_FILENO) == 0 else { fail("令牌只能从管道传入，不要手动键入。") }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard isToken(data) else { fail("内容不是服务账户令牌。") }
    guard add(arguments[1], data) else { fail("没有保存。已有的令牌不会被覆盖。") }
    print("已保存到登录钥匙串：\(arguments[1])")
case ("--remove", 2):
    guard SecItemDelete(key(arguments[1]) as CFDictionary) == errSecSuccess else { fail("没有找到这个令牌。") }
    print("已从登录钥匙串删除：\(arguments[1])。请同时在 1Password 里撤销它。")
case ("--self-test", 1):
    guard selfTest() else { fail("钥匙串自检没有通过。") }
    print("钥匙串自检通过，临时测试项已删除。")
case ("--exec", 4...):
    run(arguments[1], arguments[2], Array(arguments.dropFirst(3)))
default:
    fail("用法：--present 名称、--store 名称、--remove 名称、--self-test。", 64)
}
