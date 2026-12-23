import Foundation

/// Removes injected values from a program's output, also when one is split between two chunks.
/// It cannot recognise a value the program has transformed in its own way.
public struct StreamMasker {
    private static let mask = Array("[已隐藏]".utf8)

    private let secrets: [[UInt8]]
    private let starts: Set<UInt8>
    private var held: [UInt8] = []

    public init(_ values: some Sequence<String>) {
        var forms = Set<String>()
        for value in values.flatMap(Self.withParts) where !value.isEmpty {
            forms.insert(value)
            forms.insert(value.trimmingCharacters(in: .whitespacesAndNewlines))
            forms.formUnion(Self.jsonForms(value))
            // Without padding, so that both variants are found.
            let base64 = Data(value.utf8).base64EncodedString().trimmingCharacters(in: .init(charactersIn: "="))
            forms.insert(base64)
            forms.insert(base64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_"))
            for kept in ["-._~", "-._~/", "-._~!*'()"] {
                let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789" + kept)
                let encoded = value.addingPercentEncoding(withAllowedCharacters: plain) ?? ""
                forms.insert(encoded)
                forms.insert(encoded.replacingOccurrences(of: "%20", with: "+"))
            }
            // Programs often print a key line by line.
            forms.formUnion(value.split(whereSeparator: \.isNewline).map(String.init).filter { $0.count >= 8 })
        }
        secrets = forms.filter { !$0.isEmpty }.map { Array($0.utf8) }.sorted { $0.count > $1.count }
        starts = Set(secrets.map { $0[0] })
    }

    /// A key file stored as one field is a JSON document. Programs read it and print its private key alone.
    private static func withParts(_ value: String) -> [String] {
        func strings(_ part: Any) -> [String] {
            switch part {
            case let text as String: return text.count >= 16 ? [text] : []
            case let list as [Any]: return list.flatMap(strings)
            case let table as [String: Any]: return table.values.flatMap(strings)
            default: return []
            }
        }
        guard value.hasPrefix("{"), let document = try? JSONSerialization.jsonObject(with: Data(value.utf8)) else { return [value] }
        return [value] + strings(document)
    }

    /// Encoders disagree about slashes and about characters outside ASCII.
    private static func jsonForms(_ value: String) -> [String] {
        [JSONEncoder.OutputFormatting(), .withoutEscapingSlashes].flatMap { style -> [String] in
            let encoder = JSONEncoder()
            encoder.outputFormatting = style
            guard let data = try? encoder.encode([value]), let list = String(data: data, encoding: .utf8) else { return [] }
            let text = String(list.dropFirst(2).dropLast(2))
            let ascii = text.utf16.map { $0 < 128 ? String(UnicodeScalar(UInt8($0))) : String(format: "\\u%04x", $0) }.joined()
            return [text, ascii]
        }
    }

    public mutating func push(_ chunk: Data) -> Data { scan(held + chunk, final: false) }

    public mutating func finish() -> Data { scan(held, final: true) }

    private mutating func scan(_ bytes: [UInt8], final: Bool) -> Data {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        held = []
        var index = 0
        while index < bytes.count {
            guard starts.contains(bytes[index]) else {
                output.append(bytes[index])
                index += 1
                continue
            }
            let rest = bytes[index...]
            // Longest first: wait for a longer secret before masking a shorter one inside it.
            var matched = 0
            for secret in secrets {
                if rest.count >= secret.count {
                    if rest.starts(with: secret) { matched = secret.count; break }
                } else if !final, secret.starts(with: rest) {
                    held = Array(rest)
                    return Data(output)
                }
            }
            if matched > 0 {
                output += Self.mask
                index += matched
            } else {
                output.append(bytes[index])
                index += 1
            }
        }
        return Data(output)
    }
}
