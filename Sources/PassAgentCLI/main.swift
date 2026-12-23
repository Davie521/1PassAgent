import Darwin
import Foundation
import PassAgentCore

let version = "0.1.0"

let help = """
1passagent \(version)：让 Coding Agent 按任务使用 1Password（macOS）

  1passagent task begin   开始一个任务，写明用途、保险库、网站或程序
  1passagent task end     任务完成，许可失效
  1passagent task stop    用户叫停，不再访问 1Password
  1passagent fill         核对网站后填写登录信息，不提交
  1passagent exec         把指定密钥注入可信程序并运行
  1passagent create       新建登录或 API 凭据条目，可在本机生成密码
  1passagent edit         修改唯一条目的指定字段，分步更换密码
  1passagent status       查看任务进度、调用次数和停止原因
  1passagent doctor       离线检查本机安装

常用示例
  1passagent exec --reason "读取部署令牌，用于检查测试环境" --var DEPLOY_TOKEN -- npm test
  1passagent fill --session shop --site https://shop.example.com --check
  1passagent task begin --reason "登录订单后台，用于查询未发货订单" --vault 工作 --site https://shop.example.com

退出码
  0 完成   64 参数有误   65 网站或输入框不符   69 本机依赖不可用
  73 目标不唯一或已存在   74 写入结果未知   76 超出许可   77 已停止，不要重试
  exec 启动程序后，返回程序自己的退出码。

没有任何命令会显示密码。完整说明见 https://github.com/Davie521/1PassAgent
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
    case "task": try commands.task(rest)
    case "exec": return try commands.exec(rest)
    case "fill": try commands.fill(rest)
    case "create": try commands.create(rest)
    case "edit": try commands.edit(rest)
    case "status": try commands.status(rest)
    case "doctor": return try commands.doctor(rest)
    case "__broker" where rest.count == 1:
        chdir("/")
        umask(0o077)
        let store = try TaskStore(home: homeDirectory(environment))
        let broker = try Broker(store: store, id: rest[0], environment: environment)
        try broker.run(ready: 3)
        _exit(0)
    case let unknown?: throw Failure(.usage, "不认识的命令 \(unknown)。运行 1passagent help 查看用法。")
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
