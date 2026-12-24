# 安全边界

## 信任谁

在你信任自己账户下所有程序的 Mac 上使用。**同一 macOS 用户的其他程序可以连接任务进程、读取程序的环境变量，或直接调用已授权的 1Password CLI。** 任务编号和对话标识只防止误用，不能阻挡恶意程序。不要让不可信的助手或代码仓库使用它。

在 Codex 里不要长期放行 `1passagent exec`。它会在沙箱外运行 `--` 后面的任何程序，放行它就等于放行所有程序。

接收方能看到收到的内容：网页拿到填入的密码，`exec` 启动的程序及其子进程拿到环境变量。请先确认它们可信。登录之后的操作由外层助手约束，本工具无法保证它只做查询。

其他 macOS 用户被挡在外面：状态目录权限为 700，套接字核对对方的用户编号，填写网页前确认本机端口上的服务属于当前用户。

## 密码经过哪里

1. 每个任务有一个短期进程。它用自己的终端逐个运行官方签名的 1Password CLI，签名不符就拒绝。CLI 得到的是干净的环境，不继承调用者的会话或令牌。
2. 读到的值只在内存里，经仅限本人的套接字交给发起命令，随后丢弃，不供下一次使用。进程关闭了崩溃转储。Swift 无法保证内存立即清零。
3. `exec` 通过环境变量交给程序，并在程序的输出里隐藏这些值，包括常见的 Base64、网址和 JSON 编码。程序自行变换过的值认不出来。
4. `fill` 把值放在发给 OpenCLI 本机服务的请求正文里，走回环地址，不经过代理，也不出现在命令行。脚本先核对网址再接触值，只返回状态。
5. 写入时，隐藏字段通过标准输入交给 CLI。标题、网址、用户名和普通字段是命令行参数，运行期间本机其他进程可能看到。
6. `~/.1passagent` 里只有任务记录：用途、保险库、网站、程序、次数和结果。失败原因里可能出现条目或字段的名称，但不会有字段值。过期超过一天的记录会在下次建立任务时清理。

CLI 的错误原文可能带有其他名称，因此只归类，不转述。

## 停止与重试

用户拒绝、取消、等待超时、调用方断开或读取失败都会停止整个任务，并结束正在运行的 CLI。此后 12 小时内，同一对话里的新任务会被拦下，已打开的其他任务也不能再请求同一条目，直到命令带上用户同意的停止编号。同意一次停止，不会放行别的被拒请求。单纯的读取失败只拦截完全相同的请求。认不出对话时（没有 Codex、Claude Code 或终端标识）无法拦截，`doctor` 会提示。

在 Codex 里停止对话，不会结束正在后台等待指纹的命令，本工具也收不到通知。请在 1Password 窗口里点取消，或运行 `1passagent task stop`。

写入没有等到结果，或 CLI 在写入时报告了无法识别的错误，都报告“未知”，不会重做。已经开始的写入只会被本任务自己的停止打断。停止任务不会中断已经启动的程序。

## 改密与通行密钥

隐藏字段只能通过 JSON 写入，而 1Password 说明这种方式会[清除条目里的通行密钥](https://www.1password.dev/cli/item-edit)，CLI 也不显示条目是否含有通行密钥。所以修改登录条目的隐藏字段前，必须由用户确认并加上 `--no-passkey`。误改后可以在 1Password 的历史记录里恢复。

## 服务账户

令牌存在登录钥匙串里，只交给官方签名的 CLI，只用于两种读取。读不出令牌时直接失败，不弹出钥匙串窗口。服务账户不需要指纹，锁定 1Password 也不会撤销它，所以只授予必要保险库的只读权限。失败后不会改用个人账户。

## 用途卡

卡片只读取窗口的所属程序、位置和大小，不截屏，不读标题，也不接收输入。用途由调用方填写，不能证明身份，请以 1Password 窗口里的信息为准。归属不明时它保持隐藏，所以没有出现卡片不代表异常。

## 报告问题

请使用 GitHub 的私密漏洞报告。不要附上真实的条目名称、用途、截图或日志，用模拟数据重现即可。

---

**English summary.** Use this only where you trust every program running as your macOS user: they can reach the broker, read a program's environment or call an authorized CLI. Values stay in memory, travel over owner-only sockets or the loopback interface, and are never written to disk, logs or command lines. Only the CLI signed by AgileBits is started. Hidden fields are written as JSON over standard input, which removes a passkey from a login item, so the user must confirm with `--no-passkey`. Report vulnerabilities privately through GitHub and use made-up data.
