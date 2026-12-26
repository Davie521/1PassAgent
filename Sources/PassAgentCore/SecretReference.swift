import Foundation

/// op://vault/item/[section/]field
public struct SecretReference: Hashable, Codable, CustomStringConvertible {
    public let vault: String
    public let item: String
    public let section: String?
    public let field: String

    public init(_ text: String) throws {
        guard text.hasPrefix("op://") else {
            throw Failure(.usage, "引用要写成 op://保险库/条目/字段。")
        }
        let path = text.dropFirst(5)
        guard !path.contains("?") else {
            throw Failure(.usage, "exec 不支持带参数的引用或动态验证码。名称里有问号时请改用编号。")
        }
        try self.init(parts: path.split(separator: "/", omittingEmptySubsequences: false).map(String.init))
    }

    public init(parts: [String]) throws {
        guard (3...4).contains(parts.count), !parts.contains(where: { $0.contains("?") || $0.contains("/") }) else {
            throw Failure(.usage, "引用要写成 op://保险库/条目/字段，中间可以多一层分区。")
        }
        vault = try TextRules.name(parts[0], "保险库")
        item = try TextRules.name(parts[1], "条目")
        section = parts.count == 4 ? try TextRules.name(parts[2], "分区") : nil
        field = try TextRules.name(parts[parts.count - 1], "字段")
    }

    public var description: String {
        "op://" + [vault, item, section, field].compactMap { $0 }.joined(separator: "/")
    }

    /// The CLI only resolves references made of these characters. It rejects Chinese names before it
    /// even asks for authorization, and it expands `$`, so everything else is read through the item.
    var isPlain: Bool {
        [vault, item, section ?? "", field].allSatisfy { part in
            part.unicodeScalars.allSatisfy { scalar in
                switch scalar {
                case "a"..."z", "A"..."Z", "0"..."9", "-", "_", ".", " ": return true
                default: return false
                }
            }
        }
    }
}

/// Who answers a read. Decided before anything runs and never changed after a failure.
public enum Identity: Hashable, Codable {
    case personal(account: String?)
    case service(String)
}

/// The fewest CLI calls that cover a set of references, each one read once.
struct ReadPlan: Equatable {
    enum Step: Equatable {
        /// Any number of plain references in a single call.
        case batch(Identity, [SecretReference])
        /// Several fields of one item in a single call.
        case item(Identity, vault: String, item: String, [SecretReference])
    }

    let steps: [Step]
    let uniqueCount: Int

    init(_ references: [SecretReference], itemOnly: Set<String> = [], requiresFieldTypes: Bool = false,
         resolveVault: (String) -> String = { $0 }, identity: (String) throws -> Identity) rethrows {
        struct ItemKey: Hashable { let identity: Identity, vault: String, item: String }
        var seen = Set<SecretReference>()
        var order: [Identity] = []
        var plain: [Identity: [SecretReference]] = [:]
        var items: [(ItemKey, [SecretReference])] = []
        var positions: [ItemKey: Int] = [:]
        var targets: [String: (identity: Identity, vault: String)] = [:]
        let unique = references.filter { seen.insert($0).inserted }
        uniqueCount = unique.count

        // Typed reads always open the item. Only legacy batches need the character-set scan.
        let opened: Set<[String]> = requiresFieldTypes ? [] : Set(unique.filter { !$0.isPlain }.map { [$0.vault, $0.item] })
        for reference in unique {
            // Authorize each original vault spelling before grouping by the configured ID.
            // Keep the original references so aliases have distinct reply keys.
            let target: (identity: Identity, vault: String)
            if let known = targets[reference.vault] {
                target = known
            } else {
                target = (try identity(reference.vault), resolveVault(reference.vault))
                targets[reference.vault] = target
            }
            let who = target.identity
            let requiresItem: Bool
            if case .service(let name) = who { requiresItem = itemOnly.contains(name) } else { requiresItem = false }
            if requiresFieldTypes || requiresItem || opened.contains([reference.vault, reference.item]) {
                let key = ItemKey(identity: who, vault: target.vault, item: reference.item)
                if let index = positions[key] {
                    items[index].1.append(reference)
                } else {
                    positions[key] = items.count
                    items.append((key, [reference]))
                }
            } else {
                if plain[who] == nil { order.append(who) }
                plain[who, default: []].append(reference)
            }
        }
        steps = order.map { .batch($0, plain[$0]!) }
            + items.map { .item($0.0.identity, vault: $0.0.vault, item: $0.0.item, $0.1) }
    }
}

/// Input and output of one `op inject` call. A random marker separates values, so a value may contain
/// line breaks or anything else.
struct InjectBatch {
    let references: [SecretReference]
    private let marker = "1PA-" + UUID().uuidString + "-"

    init(_ references: [SecretReference]) { self.references = references }

    var template: Data {
        var text = ""
        for (index, reference) in references.enumerated() {
            text += "\(marker)\(index)\n{{ \(reference) }}\n"
        }
        return Data((text + "\(marker)\(references.count)\n").utf8)
    }

    /// Nil when the output does not have exactly the shape that was asked for. Searches bytes, because a
    /// value may end in a carriage return, and Swift would join that with the next line break.
    func values(from output: Data) -> [SecretReference: String]? {
        let first = Data("\(marker)0\n".utf8)
        guard output.starts(with: first) else { return nil }
        var rest = output.dropFirst(first.count)
        var values: [SecretReference: String] = [:]
        for (index, reference) in references.enumerated() {
            guard let end = rest.range(of: Data("\n\(marker)\(index + 1)\n".utf8)) else { return nil }
            // String(data:encoding:) would drop a leading byte order mark. Comparing also rejects invalid text.
            let bytes = rest[..<end.lowerBound], value = String(decoding: bytes, as: UTF8.self)
            guard value.utf8.elementsEqual(bytes) else { return nil }
            values[reference] = value
            rest = rest[end.upperBound...]
        }
        return rest.isEmpty ? values : nil
    }
}
