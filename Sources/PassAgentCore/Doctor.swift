import Darwin
import Foundation
import OpSignature

/// Local checks only. It never starts the 1Password CLI, reads an item or causes a prompt.
public enum Doctor {
    public enum Result: String { case ok, optional, failed }

    public struct Check {
        public let name: String
        public let result: Result
        public let detail: String
    }

    public static func run(environment: Environment) -> [Check] {
        let tools = Toolset.installed(environment: environment)
        var checks: [Check] = []
        func add(_ name: String, _ result: Result, _ detail: String) {
            checks.append(Check(name: name, result: result, detail: detail))
        }

        if AgentSandbox.isActive {
            add("运行环境", .failed, "在沙箱（sandbox）里，下面的结果不完整。请在沙箱外重新运行")
        }

        if let op = tools.op {
            let genuine = !tools.checksSignature || OpSignature.isGenuine(op)
            add("1Password CLI", genuine ? .ok : .failed, genuine ? "\(op)，官方签名" : "\(op) 不是官方签名，不会运行")
        } else {
            add("1Password CLI", .failed, "没有安装到 /opt/homebrew/bin 或 /usr/local/bin")
        }

        let card = answer(tools.card, ["--check"], environment)
        add("用途卡", card == 0 ? .ok : .failed, card == 0 ? "可以显示" : "无法显示。需要已登录的图形桌面")

        do {
            let store = try TaskStore(home: homeDirectory(environment))
            add("状态目录", .ok, "\(store.root.path)，仅本人可读写")
            let records = store.recent()
            let live = records.filter { (try? LocalSocket.connect(to: store.socketPath($0.id))) != nil }
            let leftovers = live.filter { $0.state != .active || $0.isExpired }
            add("任务进程", leftovers.isEmpty ? .ok : .failed, leftovers.isEmpty
                ? "运行中 \(live.count) 个，没有残留" : "有 \(leftovers.count) 个任务已结束但进程还在")
            do {
                let settings = try Settings.load(store.settings)
                if settings.serviceAccounts.isEmpty { add("服务账户", .optional, "尚未配置服务账户") }
                if settings.protectedVaults?.isEmpty == false {
                    let missing = (settings.allowedVaults ?? []).filter(settings.missingReadBinding)
                    add("按库验证", missing.isEmpty ? .ok : .optional,
                        "受保护库使用 1Password 原生验证；\(missing.count) 个普通库未绑定只读服务账户")
                }
                for account in settings.serviceAccounts {
                    let name = "服务账户 \(account.name)"
                    let legacy = account.opWhyKeychain == true
                    let helper = try legacy ? ExistingKeychain.path(account, environment: environment, op: tools.genuineOp()) : tools.keychain
                    switch answer(helper, legacy ? ["--present"] : ["--present", account.name], environment) {
                    case 0: add(name, .ok, "钥匙串已配置，匹配 \(account.vaults.count) 个库名或编号")
                    case 4: add(name, .failed, "钥匙串里有令牌，但读不出来。请解锁登录钥匙串；换过钥匙串组件时，要删除后重新保存令牌")
                    default: add(name, .failed, "钥匙串里没有令牌")
                    }
                }
            } catch {
                add("服务账户", .failed, (error as? Failure)?.message ?? "配置无法读取")
            }
        } catch {
            add("状态目录", .failed, (error as? Failure)?.message ?? "无法使用")
        }

        do {
            let status = try Browser(port: tools.browserPort).status(profile: nil)
            add("OpenCLI", .ok, "版本 \(status.version)，浏览器已连接")
        } catch {
            add("OpenCLI", .optional, "只有填写网页时需要。" + ((error as? Failure)?.message ?? ""))
        }

        let known = Conversation.identify(environment) != nil
        add("对话标识", known ? .ok : .optional, known
            ? "可以区分不同对话" : "认不出当前对话，拒绝后无法拦住另建的任务")
        return checks
    }

    private static func answer(_ path: String, _ arguments: [String], _ environment: Environment) -> Int32? {
        let launch = Launch(path: path, arguments: arguments, environment: Toolset.cleanEnvironment(environment))
        guard let result = try? capture(launch, input: nil, limit: 5, shouldStop: { false }),
              case .exited(let status) = result.end else { return nil }
        return status
    }
}
