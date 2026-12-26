import Foundation

public enum LinkMetadata {
    // Local account metadata only. No signin, item get, share link, clipboard, or vault search.
    public static func localAccount(_ environment: Environment) throws -> [String:String] {
        guard !AgentSandbox.isActive else { throw AgentSandbox.failure }
        let path = try Toolset.installed(environment: environment).genuineOp()
        let result = try capture(Launch(path:path, arguments:["account","list","--format","json"],
            environment: Toolset.cleanEnvironment(environment)), input:nil, limit:8, shouldStop:{false})
        guard case .exited(0) = result.end, !result.outputTruncated,
              let accounts = try? JSONSerialization.jsonObject(with:result.output) as? [[String:Any]],
              accounts.count == 1, let row=accounts.first,
              let account=row["account_uuid"] as? String, TextRules.isID(account.lowercased()),
              let address=(row["url"] as? String)?.lowercased(),
              let host=URLComponents(string:address.contains("://") ? address : "https://" + address)?.host,
              ["1password.com","1password.ca","1password.eu"].contains(where:{host.hasSuffix("." + $0)}) else {
            throw Failure(.scope,"无法唯一确认本机账户或登录地址，未生成定位信息。")
        }
        let config = URL(fileURLWithPath:try homeDirectory(environment)).appendingPathComponent(".config/op/config")
        if let bytes = try? Data(contentsOf:config),
           let local = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
           let active = (local["system_auth_latest_signin"] as? String)?.lowercased(), !active.isEmpty,
           active != account.lowercased() && active != (row["user_uuid"] as? String)?.lowercased() {
            throw Failure(.scope, "登录用户和本机保存的用户标识不一致。")
        }
        return ["account": account, "host":host]
    }

    static func entries(_ data:Data, name:String, vaultID:String) throws -> [[String:String]] {
        struct Entry: Decodable { struct Vault:Decodable {let id:String};let id:String;let vault:Vault }
        if data.isEmpty || String(decoding:data,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) == "null" {return []}
        guard TextRules.isID(vaultID), let records=try? JSONDecoder().decode([Entry].self,from:data) else {
            throw Failure(.scope,"无法识别条目定位目录。")
        }
        return try records.map { item in
            guard TextRules.isID(item.id),item.vault.id.lowercased()==vaultID else {
                throw Failure(.scope,"条目编号或所属库无法核对。")
            }
            return ["vault":name,"v":item.vault.id,"i":item.id]
        }
    }
}
