import Darwin
import Foundation

/// Reuse a locally authorized helper without copying the token or invoking a shell.
enum ExistingKeychain {
    private struct Binding: Decodable {
        let vaults: [String]
        let keychain: Bool
        let op_path: String
    }

    static func path(_ account: Settings.ServiceAccount, environment: Environment, op: String) throws -> String {
        let home = try homeDirectory(environment)
        let helper = home + "/.local/libexec/op-why/keychain"
        let failure = Failure(.scope, "原钥匙串组件或授权范围不匹配。未改用个人账户。")
        for path in [home + "/.op-why", home + "/.local/libexec/op-why", helper] {
            var st = stat()
            guard lstat(path, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0,
                  st.st_mode & S_IFMT == (path == helper ? S_IFREG : S_IFDIR),
                  st.st_mode & 0o100 != 0 else { throw failure }
        }
        guard let data = try TaskStore.readPrivateFile(home + "/.op-why/service.json"),
              let old = try? JSONDecoder().decode(Binding.self, from: data),
              old.keychain, old.op_path == op, !account.vaults.isEmpty,
              Set(account.vaults).isSubset(of: Set(old.vaults)) else { throw failure }
        return helper
    }

    static func allows(_ args: [String], vaults: [String]) -> Bool {
        if args.count == 5, args.prefix(2) == ["vault", "get"], args.suffix(2) == ["--format","json"] {
            return TextRules.isID(args[2]) && vaults.contains(args[2])
        }
        if args.count == 6, args.prefix(3) == ["item", "list", "--vault"], args.suffix(2) == ["--format","json"] {
            return vaults.contains(args[3])
        }
        if args.count == 8, args.prefix(3) == ["item", "list", "--vault"],
           args.suffix(4) == ["--categories", "Login", "--format", "json"] {
            return vaults.contains(args[3])
        }
        return args.count == 7 && args.prefix(2) == ["item", "get"] &&
            !args[2].isEmpty && !args[2].hasPrefix("-") && args[3] == "--vault" &&
            vaults.contains(args[4]) && args.suffix(2) == ["--format", "json"]
    }
}
