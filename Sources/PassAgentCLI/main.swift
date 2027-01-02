import Darwin
import Foundation
import PassAgentCore

#if ONEPASSAGENT_SSH
let version = "0.1.18-ssh.1-local"
#else
let version = "0.1.18-local"
#endif

let help = """
1passagent \(version)：让 Coding Agent 按任务使用 1Password（macOS）

  按库验证                普通库读操作使用已授权服务账户，受保护库使用 1Password 原生验证。

  1passagent task begin   开始任务，--agent-thread 可重复指定同任务的只读 Codex 参与者
    --allow-otp --item 条目 --expected-username 账号  仅单人、单库、单 HTTPS 网站，另获许可后使用
  1passagent task end     任务完成，许可失效
  1passagent task stop    用户叫停，不再访问 1Password
  1passagent login        用户授权后，在指定网站匹配唯一 AI 登录项，填写并提交，核对最终账号
    --site HTTPS网址 --session 会话 --profile contextId --reason 中文用途 --unattended --allow-otp --submit
  1passagent fill         默认只填顶层同源表单，工具不提交。--auto 按网址在本机允许的库中匹配
    --lookup-only --unattended  只查授权目录，返回匹配数
    --expected-username 账号    目录查询与自动填写均按登录名精确筛选，填写前再核对条目
    --login-frame 来源    指定已核实的 HTTPS 登录框，--site 指定外层地址，须有 --profile 和 --page
    --aliyun-login-frame  阿里云账密组件的兼容选项
    --check --json        challenge 表示页面仍需验证，不代表已登录，也不授权自动取码
    --fields otp [--otp-selector 选择器]  同一 --task 先填密码，再单独填写一次动态验证码
    每步指定相同的 --profile、--session、--site、--vault、--item 和 --expected-username
  1passagent ssh          可选组件，只读查询已登记 Mac 的状态，详见 ssh --help
  1passagent exec         绑定并复核接收程序后注入密钥。免交互限制传给嵌套调用
  1passagent create       新建登录或 API 凭据条目，可在本机生成密码
  1passagent edit         修改唯一条目的指定字段，分步更换密码
  1passagent status       查看任务进度、调用次数和停止原因
  1passagent audit        按库检查目录风险，只显示脱敏分类，不读取条目详情
  1passagent vault-info   按授权编号核对服务账户可见的库名，不查看条目
  1passagent doctor       离线检查本机安装

常用示例
  1passagent exec --reason "读取部署令牌，用于检查测试环境" --var DEPLOY_TOKEN -- npm test
  1passagent fill --session shop --site https://shop.example.com --check
  1passagent task begin --reason "登录订单后台，用于查询未发货订单" --vault 工作 --site https://shop.example.com

退出码
  0 完成   64 参数有误   65 网站或输入框不符   69 本机依赖不可用
  73 目标不唯一或已存在   74 写入结果未知   76 超出许可   77 已停止，不要重试
  exec 启动程序后，返回程序自己的退出码。

仅向可信页面和程序交付。输出遮盖不能覆盖所有变形。完整说明见 https://github.com/Davie521/1PassAgent
"""

/// Values may be in memory, so never leave them in a crash dump. A closed pipe is an error, not a crash.
func prepareProcess() {
    var none = rlimit(rlim_cur: 0, rlim_max: 0)
    setrlimit(RLIMIT_CORE, &none)
    signal(SIGPIPE, SIG_IGN)
    for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] where fcntl(fd, F_GETFD) < 0 { _ = open("/dev/null", O_RDWR) }
}

func run(_ arguments: [String]) throws -> Int32 {
    let environment = ProcessInfo.processInfo.environment
    let commands = Commands(environment: environment, directory: FileManager.default.currentDirectoryPath)
    let rest = Array(arguments.dropFirst())
    switch arguments.first {
    case nil, "help", "--help", "-h": print(help)
    case "--version", "-V": print("1passagent \(version)")
    #if DEBUG
    case "__test-mode": print("1passagent-fakes-enabled")
    #endif
    case "task": try commands.task(rest)
    case "ssh": try commands.ssh(rest)
    case "exec": return try commands.exec(rest)
    case "login": try commands.login(rest)
    case "fill": try commands.fill(rest)
    case "create": try commands.create(rest)
    case "edit": try commands.edit(rest)
    case "status": try commands.status(rest)
    case "link-account": try commands.linkAccount(rest)
    case "audit": try commands.audit(rest)
    case "vault-info": try commands.vaultInfo(rest)
    case "doctor": return try commands.doctor(rest)
    case "__broker" where rest.count == 1:
        chdir("/")
        umask(0o077)
        let store = try TaskStore(home: homeDirectory(environment))
        let broker = try Broker(store: store, id: rest[0], environment: environment)
        try broker.run(ready: 3)
        _exit(0)
    case .some: throw Failure(.usage, "不认识的命令。运行 1passagent help 查看用法。")
    }
    return 0
}

prepareProcess()
do {
    exit(try run(Array(CommandLine.arguments.dropFirst())))
} catch {
    let failure = error as? Failure ?? Failure(.unavailable, "出现意外错误，没有继续。")
    FileHandle.standardError.write(Data("1passagent：\(failure.message)\n".utf8))
    exit(failure.exitCode)
}
