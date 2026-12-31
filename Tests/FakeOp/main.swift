// A stand-in for the 1Password CLI. It follows the documented arguments, input, output and error text of
// version 2.44, keeps its vault in ~/fake/vault.json and records every call without any value.
import Darwin
import Foundation

let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!).appendingPathComponent("fake")
let vaultFile = base.appendingPathComponent("vault.json")
var arguments = Array(CommandLine.arguments.dropFirst())
var service: String?

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data("[ERROR] 2026/12/24 00:00:00 \(text)\n".utf8))
    exit(1)
}

func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path) }

// The same program also plays the keychain helper.
func token(_ name: String) -> Int32 {
    guard let text = try? String(contentsOf: base.appendingPathComponent("tokens/" + name), encoding: .utf8) else { return 3 }
    return text == "unreadable" ? 4 : 0
}
if arguments.first == "--present" { exit(token(arguments[1])) }
if arguments.first == "--exec" {
    service = arguments[1]
    guard token(arguments[1]) == 0 else {
        FileHandle.standardError.write(Data("1passagent-keychain：钥匙串没有交出这个令牌。\n".utf8))
        exit(1)
    }
    arguments = Array(arguments.dropFirst(3))
}

func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name) else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
    return value
}

let allArguments = arguments
if exists("require-fresh") && ProcessInfo.processInfo.environment["OP_CACHE"] != "false" {
    fail("fresh read required")
}
let account = option("--account")
let input = { () -> Data in
    var info = stat()
    fstat(STDIN_FILENO, &info)
    return info.st_mode & S_IFMT == S_IFIFO ? FileHandle.standardInput.readDataToEndOfFile() : Data()
}()
let template = String(decoding: input, as: UTF8.self)
let references = template.matches(of: #/\{\{ (op://[^}]+) \}\}/#).map { String($0.1) }

// MARK: Record the call

var process = proc_bsdinfo()
proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &process, Int32(MemoryLayout<proc_bsdinfo>.size))
// The system cannot always name a brand-new terminal, but its number is unique as well.
let terminal = process.e_tdev == UInt32.max ? "none" : "tty-\(process.e_tdev)"
let record: [String: Any] = [
    "arguments": allArguments, "service": service ?? "", "account": account ?? "", "references": references,
    "terminal": terminal, "session": Int(getsid(0)), "pid": Int(getpid()),
    "environment": ProcessInfo.processInfo.environment.keys.sorted(),
]
let log = open(base.appendingPathComponent("calls.jsonl").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
let line = try! JSONSerialization.data(withJSONObject: record) + Data([10])
_ = line.withUnsafeBytes { write(log, $0.baseAddress, $0.count) }

// MARK: Behave as planned

let callNumber = (try? String(contentsOf: base.appendingPathComponent("calls.jsonl"), encoding: .utf8))?
    .split(separator: "\n").count ?? 1
let plan = ((try? String(contentsOf: base.appendingPathComponent(service == nil ? "plan" : "service-plan"), encoding: .utf8)) ?? "allow")
    .split(whereSeparator: \.isWhitespace).map(String.init)
var behaviour = plan[min(callNumber, plan.count) - 1]
if behaviour.hasPrefix("hold-") {
    for _ in 0..<1000 where !exists("release") { usleep(20_000) }
    behaviour = String(behaviour.dropFirst(5))
}
switch behaviour {
case "deny": fail("error initializing client: authorization prompt dismissed, please try again")
case "auth-timeout": fail("error initializing client: authorization timeout")
case "fail": fail("error initializing client: something went wrong")
case "ask-account", "ask-password":
    // With a terminal the real CLI asks there and waits. Without one it fails at once.
    let question = behaviour == "ask-account" ? "No accounts configured for use with 1Password CLI.\r\n\r\nDo you want to add an account manually now? [Y/n] "
        : "Enter the password for ops@example.com at my.1password.com: "
    let screen = open("/dev/tty", O_WRONLY)
    guard screen >= 0 else { fail(question) }
    write(screen, question, question.utf8.count)
    sleep(60)
case "hang": sleep(60)
case "garbage":
    print("not json")
    exit(0)
default: break
}

// MARK: The vault

var items = (try! JSONSerialization.jsonObject(with: Data(contentsOf: vaultFile))) as! [[String: Any]]

func text(_ value: Any?) -> String { value as? String ?? "" }
func same(_ left: String, _ right: String) -> Bool { left.caseInsensitiveCompare(right) == .orderedSame }

func index(of name: String, in vault: String) -> Int {
    let known = items.indices.filter { index in
        let box = items[index]["vault"] as! [String: Any]
        return same(text(box["name"]), vault) || text(box["id"]) == vault
    }
    guard !known.isEmpty else { fail("\"\(vault)\" isn't a vault in this account. Specify the vault with its ID or name.") }
    let found = known.filter { text(items[$0]["id"]) == name || same(text(items[$0]["title"]), name) }
    guard let first = found.first else { fail("\"\(name)\" isn't an item in the \"\(vault)\" vault. Specify the item with its UUID, name, or domain.") }
    guard found.count == 1 else { fail("More than one item matches \"\(name)\". Try again and specify the item by its ID:") }
    return first
}

func fieldIndexes(_ fields: [[String: Any]], _ name: String, _ section: String?) -> [Int] {
    fields.indices.filter { index in
        guard same(text(fields[index]["label"]), name) || text(fields[index]["id"]) == name else { return false }
        guard let section else { return true }
        return same(text((fields[index]["section"] as? [String: Any])?["label"]), section)
    }
}

func save() { try! JSONSerialization.data(withJSONObject: items).write(to: vaultFile, options: .atomic) }

func show(_ item: [String: Any]) -> Never {
    // The change is already saved, but the CLI does not get to say so.
    if behaviour == "late-fail" { fail("Post \"https://my.1password.com/api\": context deadline exceeded") }
    var visible = item
    if behaviour == "incomplete" { visible["fields"] = [] }
    visible["passkey"] = nil // The real CLI does not mention passkeys either.
    print(String(decoding: try! JSONSerialization.data(withJSONObject: visible), as: UTF8.self))
    exit(0)
}

func resolve(_ reference: String) -> String {
    let path = String(reference.dropFirst(5))
    if let bad = path.unicodeScalars.first(where: { !($0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || "-_. /".unicodeScalars.contains($0))) }) {
        fail("parsing error at 1:9: invalid character in secret path: \(bad)")
    }
    let parts = path.split(separator: "/").map(String.init)
    let fields = items[index(of: parts[1], in: parts[0])]["fields"] as! [[String: Any]]
    let found = fieldIndexes(fields, parts[parts.count - 1], parts.count == 4 ? parts[2] : nil)
    guard found.count == 1 else { fail("could not read secret '\(reference)': item does not have a field '\(parts[parts.count - 1])'") }
    return text(fields[found[0]]["value"])
}

switch arguments.prefix(2).joined(separator: " ") {
case "inject":
    var output = template
    for reference in references { output = output.replacingOccurrences(of: "{{ \(reference) }}", with: resolve(reference)) }
    print(output, terminator: "")

case "item get":
    let item = items[index(of: arguments[2], in: option("--vault")!)]
    if arguments.contains("--otp") {
        guard arguments.count == 4, arguments.last == "--otp", text(item["id"]) == arguments[2],
              let fields = item["fields"] as? [[String: Any]],
              let field = fields.first(where: { text($0["type"]) == "OTP" }),
              let synthetic = field["synthetic"] as? String else { fail("missing test OTP") }
        if behaviour == "bad-code" { print("invalid"); exit(0) }
        print(synthetic)
        exit(0)
    }
    show(item)

case "vault get":
    let candidates = items.compactMap { $0["vault"] as? [String: String] }
    guard let vault = candidates.first(where: { $0["id"] == arguments[2] }) else { fail("vault not found") }
    print(String(decoding: try! JSONSerialization.data(withJSONObject: vault), as: UTF8.self))
case "vault list":
    var seen = Set<String>()
    let names = items.compactMap { $0["vault"] as? [String: String] }.filter { seen.insert($0["id"]!).inserted }
    print(String(decoding: try! JSONSerialization.data(withJSONObject: names), as: UTF8.self))
case "item list":
    let vault = option("--vault")!
    let listed = items.filter {
        let info = $0["vault"] as! [String: Any]
        return same(text(info["name"]), vault) || text(info["id"]) == vault
    }
        .map { item in
            var row = item.filter { ["id", "title", "vault", "category", "urls", "version", "tags", "additional_information"].contains($0.key) }
            if row["additional_information"] == nil, text(item["category"]) == "LOGIN",
               let fields = item["fields"] as? [[String: Any]] {
                row["additional_information"] = fields.first { text($0["purpose"]) == "USERNAME" }?["value"]
            }
            return row
        }
    print(String(decoding: try! JSONSerialization.data(withJSONObject: listed), as: UTF8.self))

case "item create":
    guard arguments[2] == "-" else { fail("expected data on stdin but none found") }
    var item = try! JSONSerialization.jsonObject(with: input) as! [String: Any]
    let vault = option("--vault")!
    item["id"] = "new" + UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(23)
    item["version"] = 1
    item["title"] = option("--title")
    item["vault"] = ["id": vault, "name": vault]
    if let url = option("--url") { item["urls"] = [["primary": true, "href": url]] }
    items.append(item)
    save()
    show(item)

case "item edit":
    let at = index(of: arguments[2], in: option("--vault")!)
    var item = items[at]
    let (vault, version) = (item["vault"], item["version"] as! Int)
    _ = option("--format")
    if !input.isEmpty, behaviour != "ignore-input" {
        // A JSON document replaces the item and silently drops its passkey, as documented.
        item = try! JSONSerialization.jsonObject(with: input) as! [String: Any]
        item["vault"] = vault
    }
    if let title = option("--title") { item["title"] = title }
    if let url = option("--url") { item["urls"] = [["primary": true, "href": url]] }
    for assignment in arguments.dropFirst(3) {
        // [section.]field[[type]][=value], where a backslash protects a dot, an equals sign or a backslash.
        var names = [""], rest = Substring(assignment)
        while let character = rest.first, character != "=", character != "[" {
            rest = rest.dropFirst()
            if character == "\\" {
                names[names.count - 1].append(rest.removeFirst())
            } else if character == "." {
                names.append("")
            } else {
                names[names.count - 1].append(character)
            }
        }
        var fields = item["fields"] as! [[String: Any]]
        let section = names.count == 2 ? names[0] : nil
        let found = fieldIndexes(fields, names[names.count - 1], section)
        if rest == "[delete]" {
            guard found.count == 1 else { fail("\"\(names[names.count - 1])\" isn't a field in the \"\(text(item["title"]))\" item") }
            if behaviour != "ignore-delete" { fields.remove(at: found[0]) }
        } else if let first = found.first, fields[first]["type"] as? String == "DATE" {
            // Dates come back as seconds since 1970, not as they were written.
            let format = DateFormatter()
            format.dateFormat = "yyyy-MM-dd"
            format.timeZone = TimeZone(identifier: "UTC")
            fields[first]["value"] = String(Int(format.date(from: String(rest.dropFirst()))!.timeIntervalSince1970))
        } else if let first = found.first {
            fields[first]["value"] = String(rest.dropFirst())
        } else {
            var field: [String: Any] = ["id": UUID().uuidString, "type": "STRING", "label": names[names.count - 1], "value": String(rest.dropFirst())]
            if let section { field["section"] = ["id": section, "label": section] }
            fields.append(field)
        }
        item["fields"] = fields
    }
    item["version"] = version + 1
    items[at] = item
    save()
    show(item)

default:
    fail("unknown command \"\(arguments.joined(separator: " "))\" for \"op\"")
}
