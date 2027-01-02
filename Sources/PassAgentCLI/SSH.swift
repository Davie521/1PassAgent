import Foundation
import PassAgentCore

extension Commands {
    func ssh(_ raw: [String]) throws {
        if raw == ["--help"] || raw.isEmpty {
            print(
                """
                只读 SSH 状态检查（用 scripts/build-ssh.sh 构建，每次独立连接）
                  1passagent ssh 别名 status --check
                  1passagent ssh 别名 status --unattended --reason "检查主机运行状态和磁盘余量" [--json]
                只允许已登记的普通库与专用密钥，禁止任意命令、交互终端和转发。
                """)
            return
        }
        let args = try Arguments(
            raw, options: ["reason"], flags: ["unattended", "json", "check"], words: 2)
        guard args.words.count == 2, args.words[1] == "status",
            args.has("check") != args.has("unattended"), environment["ONEPASSAGENT_TASK"] == nil,
            environment["ONEPASSAGENT_UNATTENDED"] != "1", !AgentSandbox.isActive
        else { throw Failure(.usage, "只允许独立的 ssh 别名 status 任务。须指定 --unattended 或离线 --check。") }
        let alias = args.words[0]
        let target = try SSHStatus.load(alias: alias, home: homeDirectory(environment))
        if args.has("check") {
            print(args.has("json") ? #"{"checked":true,"online":false}"# : "已核对本机只读授权与接收程序，未读取条目或连接远端。")
            return
        }
        let (plan, scope) = try target.plan()
        let (reply, _) = try perform(.values(plan), args, scope: scope)
        guard case .sshStatus(let up, let total, let free) = reply
        else { throw Failure(.unavailable, "无法核实主机状态。") }
        if args.has("json") {
            let result: [String: Any] = [
                "host": alias, "uptimeSeconds": up, "totalKiB": total, "freeKiB": free,
            ]
            print(
                String(
                    decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]),
                    as: UTF8.self))
        } else {
            let gib = String(format: "%.1f", Double(free) / 1_048_576)
            print("\(alias) 在线，已运行 \(up/86400) 天 \(up/3600%24) 小时 \(up/60%60) 分钟，系统盘可用 \(gib) GiB。")
        }
    }
}
