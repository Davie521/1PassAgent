import Foundation
import Security

/// Only the 1Password CLI signed by AgileBits is ever started.
public enum OpSignature {
    public static let locations = ["/opt/homebrew/bin/op", "/usr/local/bin/op"]

    private static let rule =
        #"identifier "com.1password.op" and anchor apple generic and certificate leaf[subject.OU] = "2BUA8C4S2C""#

    /// First installed CLI, before any signature check.
    public static func installed() -> String? {
        locations.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func isGenuine(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let flags = SecCSFlags(rawValue: 0)
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess,
              SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess,
              let code, let requirement else { return false }
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }
}
