# 1PassAgent

让 Codex 这类编程助手按任务使用 1Password：填写网站登录、把密钥交给程序、生成和更换密码。用户说清楚要做的事，助手在这个范围内做完。密码不会出现在对话、命令或日志里，用户拒绝一次，整个任务就停下。

[English](README.en.md) · [Codex 技能](skill/1passagent/SKILL.md) · [安全边界](SECURITY.md) · [测评结果](docs/evaluation.md) · [MIT](LICENSE)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/card-dark.png">
  <img src="docs/images/card-light.png" width="406" alt="用途卡示例：读取部署令牌，用于检查测试环境的构建状态。下方列出操作、项目、保险库、条目和接收程序。">
</picture>

出现新的 1Password 授权窗口时，旁边会显示这张卡片，说明是哪个项目、为了什么、要把哪个条目交给谁。批准、取消和指纹验证都仍在 1Password 里完成。

> **当前状态：0.1.1。** 模拟环境、真实浏览器和真实 Codex 程序里的测试已经通过。真实 1Password 账户的授权弹窗**还没有测过**，请先按[真机验收清单](docs/device-checklist.md)用专门的测试条目试一遍，再决定是否替换现有工具。

## 它做什么

- **能不取密就不取密。** 网站已登录正确账号时直接继续，访问 1Password 的次数为零。
- **能一次读完就不分开读。** 同一条目的账号和密码读一次；两个变量引用同一字段读一次；同一任务里十个相同的并发请求也只读一次。
- **先核对，再填写，从不提交。** 协议、主机名、端口、标签页、输入框类型和条目登记的网址都要一致。
- **拒绝就是停止。** 排队的请求全部取消，不换账号、不重试。同一对话里另建任务也会被拦下，直到用户同意。
- **任务之间互不相通。** 每个任务有自己的进程和终端，结束后一起消失，不保存读到的值。

## 安装

需要 macOS 13 或更新版本，以及 [1Password CLI](https://www.1password.dev/cli/get-started)，并在 1Password 应用里[开启 CLI 集成](https://www.1password.dev/cli/app-integration)。填写网页另需 [OpenCLI](https://github.com/jackwener/opencli) 和它的 Chrome 扩展。

```sh
gh release download -R Davie521/1PassAgent -p '*.zip'
unzip 1passagent-*-macos.zip && cd 1passagent-*-macos
./scripts/install.sh
1passagent doctor
```

也可以从源码安装，需要 Xcode 16 或更新版本：`git clone https://github.com/Davie521/1PassAgent && cd 1PassAgent && ./scripts/install.sh`。

安装到 `~/.local`，不需要 sudo，同时把技能放进 Codex 读取的 `~/.agents/skills`。`--rollback` 换回上一个版本，`--uninstall` 卸载。安装程序不会改动 op-why、fnox-why、opencli-fill 或 1Password 设置。程序没有做 Apple 公证，用上面的命令下载不会触发提示；用浏览器下载时请改为从源码安装。

## 在 Codex 里使用

新开一个会话，点名技能再说要做的事，例如“$1passagent 用工作账号查一下这周还有哪些订单没发货”。

- **为什么要点名：** Codex 从 0.176 起默认只让模型看到技能的名字，看不到说明。想直接说事，可以在 `~/.codex/AGENTS.md` 里加一句：“网站需要登录、程序需要密钥，或者要保存、更换密码时，使用 1passagent 技能。”
- **Codex 会问能否在沙箱外运行。** 请只允许这一次。长期放行 `1passagent exec`，等于让它启动的任何程序都绕过沙箱。
- **按停止只停下对话。** 正在等指纹的命令还在后台，请在 1Password 窗口里也点取消。

## 直接使用

```sh
# 把部署令牌交给测试程序。变量定义在 fnox.toml，输出里的令牌会被隐藏
1passagent exec --reason "读取部署令牌，用于检查测试环境" --var DEPLOY_TOKEN -- npm test

# 先看是否已登录，不访问 1Password；需要时再填写，不提交
1passagent fill --session shop --site https://shop.example.com --check \
  --account-selector .user-name --account-text ops@example.com
1passagent fill --session shop --site https://shop.example.com \
  --reason "登录订单后台，用于查询未发货订单" --vault 工作 --item 订单后台

# 在本机生成 20 位密码，直接存进 1Password
1passagent create login --reason "新建供应商登录，用于首次注册" --vault 工作 --title 供应商 \
  --url https://supplier.example.com --username ops@example.com --generate-password --length 20
```

| 命令 | 作用 |
| --- | --- |
| `task begin` `end` `stop` | 写明用途、保险库、网站或程序，让多条命令共用一次许可；结束或叫停 |
| `fill` | 核对网站后填写登录、注册或改密表单 |
| `exec` | 把指定密钥注入可信程序并运行 |
| `create` `edit` | 新建登录或 API 凭据，修改唯一条目的指定字段，分步更换密码 |
| `status` | 任务进度、实际调用次数、停止原因 |
| `doctor` | 离线检查安装，不访问 1Password |

没有任何命令会显示密码。`fnox.toml` 只支持 1Password 引用的部分，不支持 profile 和 import：

```toml
[providers.team]
type = "1password"
vault = "Development"

[secrets]
DEPLOY_TOKEN = { provider = "team", value = "Deploy API/credential" }
```

更换网站密码分四步：先把新密码存为待启用，填进改密页面，确认网站接受，再正式启用。任何一步失败，新密码都还在 1Password 里，不会丢。做法和退出码见[技能说明](skill/1passagent/SKILL.md)，无人值守的程序见[服务账户](skill/1passagent/references/service-accounts.md)。

## 工作方式

```
助手的命令 ──本地套接字──▶ 任务进程（每个任务一个，自带终端）──▶ 1Password CLI ──▶ 1Password 应用
     │                      合并相同请求 · 逐个执行 · 首次拒绝即停止          └▶ 用途卡
     ├──环境变量──▶ 可信程序（输出经过隐藏处理）
     └──本机回环──▶ OpenCLI ──▶ Chrome 里核对过的那个标签页
```

1Password 把授权绑定在终端上。每个任务使用自己的终端，所以同一任务的多次读取通常只需授权一次，不同任务各自授权。空闲十分钟后任务进程退出，下次读取由 1Password 重新验证。任务本身仍然有效，已登录的网站可以继续用。

首版不做的事：自动填写动态验证码、删除条目、定时执行、跨设备授权，以及完整的 fnox 配置语言。

## 开发

```sh
swift build --build-tests && swift test --skip-build --parallel
```

测试使用模拟的 1Password CLI 和真实的网页引擎，不访问任何账户，也不会弹出窗口。端到端测试使用真实的 [Chrome 和 OpenCLI](Tests/BrowserE2E/run.mjs)，以及真实的 [Codex](Tests/CodexE2E/run.mjs)。

用途卡和钥匙串组件部分源自 [op-why](https://github.com/Davie521/op-why)（[MIT](LICENSES/op-why.txt)）。本项目是独立的第三方工具，与 1Password、OpenAI 和 OpenCLI 没有隶属关系。
