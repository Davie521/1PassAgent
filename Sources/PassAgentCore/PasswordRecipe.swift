import Foundation

/// What a site accepts. The caller passes only this, never a password.
public struct PasswordRecipe: Codable, Equatable {
    public static let defaultSymbols = "!@#$%^&*-_=+?"

    public var length: Int
    public var symbols: String
    public var digits: Bool
    public var uppercase: Bool
    public var avoidsLookalikes: Bool

    public init(
        length: Int = 24, symbols: String = defaultSymbols, digits: Bool = true,
        uppercase: Bool = true, avoidsLookalikes: Bool = false
    ) throws {
        guard (8...128).contains(length) else { throw Failure(.usage, "密码长度要在 8 到 128 之间。") }
        guard symbols.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 }),
              !symbols.contains(where: { $0.isLetter || $0.isNumber }) else {
            throw Failure(.usage, "符号只能是英文标点，不含空格。")
        }
        self.length = length
        self.symbols = symbols
        self.digits = digits
        self.uppercase = uppercase
        self.avoidsLookalikes = avoidsLookalikes
    }

    var classes: [[Character]] {
        let lookalikes = Set("0O1lI")
        return ["abcdefghijklmnopqrstuvwxyz", uppercase ? "ABCDEFGHIJKLMNOPQRSTUVWXYZ" : "",
                digits ? "0123456789" : "", symbols]
            .map { Array($0).filter { !avoidsLookalikes || !lookalikes.contains($0) } }
            .filter { !$0.isEmpty }
    }

    /// The default generator is the system's cryptographic one. Drawing again until every class appears
    /// keeps all accepted passwords equally likely.
    public func generate() -> String {
        var generator = SystemRandomNumberGenerator()
        return generate(using: &generator)
    }

    func generate(using generator: inout some RandomNumberGenerator) -> String {
        let classes = classes
        let alphabet = Array(Set(classes.flatMap { $0 })).sorted()
        while true {
            let password = (0..<length).map { _ in alphabet.randomElement(using: &generator)! }
            if classes.allSatisfy({ group in password.contains(where: group.contains) }) { return String(password) }
        }
    }
}
