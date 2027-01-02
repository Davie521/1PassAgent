# 1PassAgent

让 Codex 这类编程助手按任务使用 1Password：填写网站登录、把密钥交给程序、生成和更换密码。用户说清楚要做的事，助手在这个范围内做完。工具尽量减少明文进入对话、命令和日志的机会。拒绝授权后停止当前任务。接收程序和网页必须可信。

[English](README.en.md) · [Codex 技能](skill/1passagent/SKILL.md) · [安全边界](SECURITY.md) · [测评结果](docs/evaluation.md) · [更新记录](CHANGELOG.md) · [MIT](LICENSE)

**可选功能** · [只读 SSH 状态检查](docs/ssh-status.md) 使用独立密钥获取已登记 Mac 的运行时长和磁盘余量。需要单独构建并授权登记。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/card-dark.png">
  <img src="docs/images/card-light.png" width="406" alt="用途卡示例：读取部署令牌，用于检查测试环境的构建状态。下方列出操作、项目、保险库、条目和接收程序。">
</picture>

出现新的 1Password 授权窗口时，旁边会显示这张卡片，说明是哪个项目、为了什么、要把哪个条目交给谁。授权由 1Password 桌面应用处理。

## 按库验证（本机版）

配置受保护库后，普通库读操作只使用已经绑定的服务账户。AI、Work 和 Share 等普通库需要分别授权、绑定并验证。仅列入 `allowed_vaults` 不授予服务账户访问权限。没有绑定时停止，并由 `doctor` 报告未绑定的普通库数量。使用 `--unattended` 指定服务身份，普通库的写入仍需单独授权。

重要账号放在受保护库。读取时明确指定库和单一条目，1Password 原生验证由桌面应用和终端会话管理。1PassAgent 不另发验证请求。认证方式和授权复用规则见 [1Password 官方说明](https://www.1password.dev/cli/app-integration-security)。

升级前结束旧任务，脚本移除旧版 `--important` 参数。工具按所属库处理，网址、名称和标签只用于匹配、核对或盘点。升级不会移动条目。原先存放在普通库中的重要账号按普通库规则读取。

> **[下载 1PassAgent v0.1.16](https://github.com/Davie521/1PassAgent/releases/tag/v0.1.16)** · macOS 13+，Apple 芯片和 Intel 通用。自动提交默认关闭，普通 `fill` 仍只填写。自动登录验收采用模拟保险库，真实账户授权、指纹次数和服务账户 OTP 仍需[真机验收](docs/device-checklist.md)。

[隔离方案](docs/credential-isolation.md) · [防御性审查](docs/security-review.md) · [服务账户配置](skill/1passagent/references/service-accounts.md)

## 它做什么

- **能不取密就不取密。** 网站已登录正确账号时直接继续，访问 1Password 的次数为零。
- **合并相同读取。** 普通登录的账号和密码一次读取。注入多个字段时，相同身份下经配置映射到同一库编号、同一条目名称或编号的字段合并读取。同一任务内相同的并发普通读取共用结果。专用 TOTP 登录不合并。
- **普通 `fill` 只填写，不提交。** 协议、主机名、端口、标签页、输入框类型和条目登记的网址都要一致。
- HTTP 仅支持本机回环和 RFC 1918 私有 IPv4 地址。条目网址需显式写 `http://` 并使用相同的主机和端口。HTTP 本身不加密凭据。
- **拒绝就是停止。** 排队的请求全部取消，不换账号、不重试。同一对话里另建任务也会被拦下，直到用户同意。
- **任务之间互不相通。** 每个任务有自己的进程和终端，结束后一起消失，不保存读到的值。

## 只指定网站的登录（0.1.16，默认关闭）

用户点名网站并已明确授权个人普通账号的自动登录、提交与 TOTP 时，助手先用独立 OpenCLI 会话打开已核实的 HTTPS 登录页，优先复用已核实的会话。未登录时使用新命令，无需把条目名称、用户名、密码或验证码提供给助手。

```sh
1passagent login --site https://shop.example.com --session shop --profile CONTEXT_ID \
  --reason "登录测试商店并验证身份，用于核对订单" --unattended --allow-otp --submit --json
```

- 仅限已获授权的 `AI` 库。需将 `AI` 通过 `vault_ids` 绑定到原生只读服务身份的库编号，同时列入 `allowed_vaults`、`login_vaults` 与 `otp_vaults`，另行明确设置 `"automatic_login_vault": "AI"`。配置和组件变更需另获本人许可。旧兼容组件不可用。
- Broker 只按完整来源查目录，零个或多个候选时不读密码。唯一候选按稳定 ID 读取。支持同页用户名密码或分步登录，以及可选的验证器挑战。核对账号、条目版本和同一标签页。必须是同源 HTTPS POST、唯一可辨认的原生提交按钮。有验证码时，验证码页和最终页面都需要清晰显示匹配的账号。默认识别 `[data-account]`、`[data-testid=user-email]`、`.user-name` 或 `.who`，可指定已核实的 `--account-selector`。
- 仅在提交后观察到对应账号、没有可见表单时报告成功。结果不明时停止，不自动重试。普通 `fill` 仍不会主动提交。跨站 SSO、验证码图片、短信、邮件、Passkey、交易确认及不符合条件的自定义表单不能由此命令完成。不要放宽来源限制或手动切换取密方式来处理不匹配。
- 主域名只用于脱敏盘点。即使来自同一主域，不同登录主机也需要分别核实。不要凭主域推断已获凭据交付许可。

## 从 v0.1.1 升级

升级或回退前先结束仍在执行的任务。新版本允许查看和停止旧任务，但拒绝用没有策略摘要的旧任务继续取密。

- 任务绑定开始时的本机配置、1Password CLI 配置目录和接收程序文件。配置变化、服务身份重新绑定、程序被更新或替换时，先重新核对授权范围。程序文件须归本人或 root 所有，且组和其他用户不可写。
- 安装脚本默认保留钥匙串组件。旧组件可能不支持目录查询和验证码。更换组件可能使原令牌不可读，先确认有可恢复的令牌来源并取得本人同意，详见[服务账户说明](skill/1passagent/references/service-accounts.md)。
- 单次任务在实际填写后或业务程序成功启动后结束。工具会在交付前复核停止记录。停止不能撤回已发送的内容、结束业务程序或退出网站。已结束任务不能再报告停止成功，已停止任务也不能被标为正常结束。
- 单次 `exec` 使用服务身份时，嵌套调用继承免交互限制。多个命令需要共同使用服务账户时，在 `task begin` 明确指定 `--unattended`。不要让不可信程序接收密钥。
- 所有填写模式都拒绝跨来源表单，即使显式指定了条目。`fill --check --json` 返回 `challenge` 表示页面仍在要求验证，不能据此认定已登录或自动获取验证码。只在获准后使用专用流程。
- 改密清理结果未知或回执仍有待启用字段时，退出码为 74。先核实当前密码和待启用字段的实际状态，不自动重做。

## 安装

需要 macOS 13 或更新版本，以及 [1Password CLI](https://www.1password.dev/cli/get-started)，并在 1Password 应用里[开启 CLI 集成](https://www.1password.dev/cli/app-integration)。填写网页另需 [OpenCLI](https://github.com/jackwener/opencli) 和它的 Chrome 扩展。

```sh
gh release download v0.1.16 -R Davie521/1PassAgent -p '1passagent-v0.1.16-macos.zip*' &&
shasum -a 256 -c 1passagent-v0.1.16-macos.zip.sha256 &&
unzip 1passagent-v0.1.16-macos.zip &&
cd 1passagent-v0.1.16-macos &&
./scripts/install.sh &&
1passagent doctor
```

也可以从源码安装，需要 Xcode 16 或更新版本：`git clone https://github.com/Davie521/1PassAgent && cd 1PassAgent && ./scripts/install.sh`。

安装到 `~/.local`，不需要 sudo，同时把技能放进 Codex 读取的 `~/.agents/skills`。`--rollback` 换回上一个版本，`--uninstall` 卸载。安装程序不会改动 op-why、fnox-why、opencli-fill 或 1Password 设置。程序使用本地签名，未经 Apple 公证。遇到系统安全提示时可从对应版本的源码构建，不要关闭系统保护。回退只切换程序和技能，不会还原钥匙串组件。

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
| `login` | 已授权时匹配 AI 库唯一账号并提交登录，默认关闭 |
| `exec` | 把指定密钥注入可信程序并运行 |
| `create` `edit` | 新建登录或 API 凭据，修改唯一条目的指定字段，分步更换密码 |
| `status` | 任务进度、实际调用次数、停止原因 |
| `audit` | 指定库的目录风险提示 |
| `vault-info` | 核对服务账户已授权的库名 |
| `doctor` | 离线检查安装，不访问 1Password |

工具不主动打印凭据。程序日志、页面脚本和变形输出可能暴露明文。`fnox.toml` 只支持 1Password 引用的部分，不支持 profile 和 import：

```toml
[providers.team]
type = "1password"
vault = "Development"

[secrets]
DEPLOY_TOKEN = { provider = "team", value = "Deploy API/credential" }
```

更换网站密码分四步：先把新密码存为待启用，填进改密页面，确认网站接受，再正式启用。写入结果未知时先核实网站与条目状态，切勿自动重做。做法和退出码见[技能说明](skill/1passagent/SKILL.md)，无人值守的程序见[服务账户](skill/1passagent/references/service-accounts.md)。

## 分步登录与动态验证码（0.1.14-local）

普通登录不包含第二因素。只有用户明确同意本次登录同时使用密码和 TOTP 才能开始以下流程。只用已核实的单个登录条目和账号。下例中的任务编号、浏览器 contextId、站点和条目都需替换。各步分别运行，不能串成自动重试脚本。

```sh
1passagent task begin --reason "登录测试商店并填写动态验证码，用于核对订单" --allow-otp --minutes 5 \
  --vault 测试库 --site https://shop.example.com --item 商店 --expected-username tester

# 在同一标签页先检查登录状态，再按需要填写密码
1passagent fill --task TASK --profile CONTEXT_ID --session shop --site https://shop.example.com \
  --vault 测试库 --item 商店 --expected-username tester --check
1passagent fill --task TASK --profile CONTEXT_ID --session shop --site https://shop.example.com \
  --vault 测试库 --item 商店 --expected-username tester

# 仅在获准推进且网站进入登录验证器页面后执行
1passagent fill --task TASK --profile CONTEXT_ID --session shop --site https://shop.example.com \
  --vault 测试库 --item 商店 --expected-username tester --fields otp --check
1passagent fill --task TASK --profile CONTEXT_ID --session shop --site https://shop.example.com \
  --vault 测试库 --item 商店 --expected-username tester --fields otp
1passagent task end --task TASK
```

- 用户名、密码分两页时用 `--fields username` 和 `--fields password`，密码也可单独作为第一步。每一步都要先看页面。工具不点击提交，网站可能收到输入事件就提交。验证码填写后不要截图、回读输入值或重复点击。
- 单人手动任务，单库、单 HTTPS 来源，禁止协作、写入、程序执行、自动发现及跨域表单。工具核对条目账号和版本、OpenCLI 进程、浏览器配置、会话和标签页。若页面显示账号，另用 `--account-selector` 与相同的 `--account-text` 核对。工具无法证明网站后端正在验证哪个账号。
- 仅支持唯一 TOTP 字段的标准 URI、6 或 8 位、30 或 60 秒周期。仅填单个空白可见的 text、tel 或 password 输入框，识别 `autocomplete="one-time-code"` 或明确的 OTP 名称。可用 `--otp-selector` 消除歧义。短信、邮件、恢复码、交易确认、分格输入框不支持。输入框标记本身无法证明验证码用途。
- 密码填写后 180 秒内最多交付一次。临近换码先等下个周期，取码后剩余不足约 5 秒、页面变化或任务进程重启时停止。拒绝、取消或失败不自动重试。动态验证码通过官方 [item get --otp](https://www.1password.dev/cli/reference/management-commands/item) 获取，Broker 直接填写。普通 CLI 调用可能复用同一终端的授权，单独的许可标志不保证弹出第二次指纹确认。
- 服务账户默认关闭验证码交付，另需 `otp_vaults`、原生兼容组件及开始任务时的 `--unattended`，见[配置说明](skill/1passagent/references/service-accounts.md)。高价值账户请保留独立第二因素。
- `exec` 现在按条目读取并检查字段类型，拒绝 OTP 及带参数的引用。一个条目中的多个变量仍合并，多条目可能增加 CLI 调用。Broker 会短暂接触整条记录。接收程序不再继承上游的 1Password 服务、会话和 Connect 认证变量。

## 嵌入式账密登录（本机版）

核实外层网站和实际接收输入的登录服务，确认本次授权包含这两个 HTTPS 来源。先检查同一浏览器配置、会话和标签页中的账密框。只把协议、主机和端口传给 `--login-frame`。

```sh
1passagent fill --site https://shop.example.com --login-frame https://login.example.com --session "$session" --profile "$context" --page "$page" --check
```

这个例子可匹配登记了 `https://shop.example.com`、`https://login.example.com` 或 `https://example.com` 的记录。多个地址指向同一条记录只计一次。多条记录匹配时停止自动填写。同站主域名匹配仅用于标准 HTTPS 端口，并用包含私有托管规则的公共后缀列表划分站点。不同站点的嵌入登录只接受两个已核实的来源，填写时需要指定库和条目。

检查通过后，可在获准范围内用 `--auto --lookup-only --unattended` 只查数量。嵌入式填写仅处理单次任务中的空白用户名和密码框，提交及后续验证另行处理。阿里云的 `--aliyun-login-frame` 继续可用。账号验证方式遵循所在库的策略。

## 站点识别（0.1.13-local）

目录盘点在本机离线匹配 [Public Suffix List](https://publicsuffix.org/list/) 的 ICANN 后缀，支持 12306.cn 等数字域名和多级地区后缀。域名仅用于辨认网站，登录仍按完整来源核对。没有公网主域时可从已登记的协议、路径或常用端口推断服务类型。只显示固定的用途标签，不连接目标设备，不输出地址或路径。站点身份、账号归属和实际权限需分别判断。

## 目录风险盘点（0.1.7-local）

`1passagent audit --vault 示例库 --unattended --reason "盘点已授权账户的失陷风险" --json`。只查指定库的条目目录，服务账户模式可重复指定库。进程内按标题、类别和站点推断风险，返回库名、条目编号尾码、类型及固定标签。不请求条目详情，另附可识别的站点主域提示，不显示原始标题、完整网址、账户、密码或备注。提示只供审核，不证明实际权限，不会自动更改条目。

目录和标签本身也属于隐私，请勿上传。旧版本的原生钥匙串组件可能不支持目录命令。

## 限制可用保险库（0.1.6-local）

在本机配置中用 `allowed_vaults` 指定普通库。未列入普通或受保护范围的库和未知编号不可读写。用 `vault_ids` 将现有库名映射到已授权的服务账户库编号，服务账户的 `vaults` 只需保留这些编号。用 `login_vaults` 再限定自动登录范围。库名映射不授予新的服务账户权限。

重要保险库可单独配置为 `"protected_vaults": ["Work Important"]`。同时保留明确的普通库 `allowed_vaults`，两份列表不可重叠。受保护库通过个人账户追加新条目，无需列目录查重。读取时须明确指定一个条目，验证由 1Password 原生授权处理。禁止使用服务账户、无人值守、自动匹配、协作、TOTP、盘点和编辑。

如怀疑库已改名，可用 `1passagent vault-info --unattended --vault <已授权编号> --reason "核对授权库当前名称"`，仅返回库名，不读取条目。每个编号传一次 `--vault`。更换组件前检查本机钥匙串绑定。

## 服务账户登录（0.1.4-local）

配置服务账户后，可在配置文件顶层设置 `"login_vaults": ["Automation", "Testing"]`。库名未知时，使用 `fill --lookup-only --unattended` 按网址查询这些授权库，只返回匹配数，不读字段或填表单。已授权免交互登录时，可以使用 `fill --unattended`，省略库名和条目名，跨库唯一匹配才读取。查询失败不会转到个人账户。参见[服务账户说明](skill/1passagent/references/service-accounts.md)。

## 每次核实当前条目

自动查找每次重新查询当前获准的登录目录。条目在两次操作之间移到另一个已授权且列入自动查找范围的普通库时，下一次操作使用新匹配。显式指定库或字段引用时只查指定目标。库不一致、查询和读取之间条目被移动或目录提供的版本已变化时停止。受保护库仅接受明确授权的指定条目，同一任务还会核对实际库号和条目号。

工具为官方 CLI 和随项目构建的钥匙串组件设置 [`OP_CACHE=false`](https://www.1password.dev/cli/reference#cache-item-and-vault-information)。已安装的独立钥匙串组件可能自己重建环境，升级前须单独核实。1Password 客户端和服务端的同步进度仍会影响结果。

## 按网址与登录名查找（0.1.17-local）

先核实网站、浏览器配置和目标账号。同一任务固定 `--profile`、`--session` 和标签页。已知登录邮箱或用户名时，在检查、查找和获准填写时使用同一 `--expected-username`。分步执行，每步确认结果后再继续。

```sh
1passagent fill --check --session shop --site https://shop.example.com --expected-username tester
1passagent fill --auto --lookup-only --unattended --session shop --site https://shop.example.com --expected-username tester --reason "核对测试商店登录账号" --json
```

已知库用 `--vault` 限定一个库。省略时按 `login_vaults` 现查。单库任务沿用唯一授权库，多库免交互任务取授权库与 `login_vaults` 的交集。没有可用范围时停止，不自动定位个人库。

1. 默认按协议、主机和端口匹配，嵌入式登录按上文核实的来源匹配。未给登录名时只统计网站候选。
2. 指定登录名时，仅在同站 Login 目录记录中精确比较账号提示。区分大小写，不猜别名，不从标题推断。三条同站记录中仅一条符合时返回 `matches=1`、`usernameFiltered=true`、`reads=0`。同名记录仍分开计数。目录缺少可用账号提示时停止，不批量打开候选。
3. 仅在唯一匹配且获准登录后，使用相同参数去掉 `--lookup-only` 并写明登录用途。填写前重新查询，按编号读取唯一候选，核对真实用户名、网站及版本。表单已选账号时，单填密码必须提供匹配的登录名。跨域提交、注册、修改密码不能用自动模式。`fill` 不主动提交，也不修改保险库。

### 预选账号和联系邮箱（0.1.18-local）

登录名本身是邮箱时，仍优先使用默认的 `username,password`。若显式使用 `email,password`，条目中的邮箱必须与登录名相同。两者冲突时不会向页面交付任一字段。

只填密码前，工具会核对同一表单中可识别的账号输入框、隐藏账号字段和下拉选择。网页在填写时换号，或在取值后无法安全完成填写，当前任务会停止。即使网页已经恢复，复用已停止任务也会返回 77。不要自动重试。独立的 `--check` 只检查页面。

没有提供目标登录名时，自动填写仍会核对本次目录与条目实际用户名。已使用过的受保护任务若因空闲等原因失去原生终端，后续请求在读取前停止。此时需重新核实授权，不能按旧标题直接重试。

使用 `--account-selector` 时，请选择只显示完整登录名的元素，并将 `--account-text` 设为该登录名。提供了两项账号参数时，`--account-text` 与 `--expected-username` 必须相同。普通登录只给前者时，会将其作为目标账号。开始任务后检测到服务身份或配置变化，会使这次任务失效。

为避免把密码填给另一个人，同一登录表单中无法判断用途的预填值也会参与核对。手机号、无标签的只读字段和指定的隐藏账号控件都在范围内。复杂表单上的无关预填值可能导致拒填。此时应先核实网页，不要尝试换库或绕过账号核对。

账号下拉框的选项文字和提交值必须一致。空值、多个选中项、显示名与提交值不同都会停止本次填写。单填密码并明确指定账号选择器时，页面必须包含匹配的标记。

普通 `--fields password` 需要指定目标登录名，并在网页上找到一致的预选账号或账号标记。也会检查表单外的账号控件和携带账号值的提交按钮。只有密码框且没有可核实账号的页面会停止。专用分步登录可以沿用已核实的用户名步骤，前提是任务、标签页和条目仍然一致。

仅出现一个未指定的隐藏用户名或页脚邮箱不足以证明登录目标。按钮上的账号提示、状态栏和嵌套文本若互相矛盾，需先核实网页。网页身份不明确时不要用其他账号试填。

控件的辅助名称、显示文字和提交值之间出现冲突也会拒填。受保护条目的一次 `exec` 若要读取多个字段，请为所有引用使用完全相同的库名和条目名，包括大小写。

## 多个 Codex 对话使用一个只读任务（本地 0.1.2-local）

同一对话内的多个进程直接共用一个任务编号。若同一件事涉及多个不同的 Codex 对话，先确认参与对话和授权范围，由发起者执行一次：

```sh
1passagent task begin --reason "读取测试令牌，用于并行验收" --vault 开发 --program /usr/bin/true --agent-thread <参与方的CODEX_THREAD_ID>
```

每个额外参与方分别写一次 `--agent-thread`。所有参与者都要使用返回的同一任务编号：

```sh
1passagent exec --task <任务编号> --env CHECK=op://开发/测试服务/credential -- /usr/bin/true
1passagent status --task <任务编号>
```

第一次取密时创建专属终端。完全相同的并发读取合并，顺序请求仍重新读取。此时参与者对同一库另开任务会被拦截。库名和编号混用时因无法离线排除重叠，也会拦截。发起者负责 `task end --task <任务编号>`，任一参与者可 `task stop --task <任务编号>`。拒绝和超时会在每个参与对话中留下停止记录。空闲退出后再读取会新建终端。没有全局共享授权。

## 工作方式

```
助手的命令 ──本地套接字──▶ 任务进程（每个任务一个，自带终端）──▶ 1Password CLI ──▶ 1Password 应用
     │                      合并相同请求 · 逐个执行 · 首次拒绝即停止          └▶ 用途卡
     ├──环境变量──▶ 可信程序（输出经过隐藏处理）
     └──本机回环──▶ OpenCLI ──▶ Chrome 里核对过的那个标签页
```

[个人账户 CLI 集成](https://www.1password.dev/cli/app-integration-security)按账户与终端授权。每个任务使用自己的终端，同一任务可能复用授权，实际提示次数需真机确认。空闲十分钟后任务进程退出，下次读取由 1Password 重新验证。任务本身仍然有效，已登录的网站可以继续用。

当前不支持删除条目、定时执行、跨设备授权或完整的 fnox 配置语言。

## 开发

```sh
swift build --build-tests && swift test --skip-build --parallel
```

测试使用模拟的 1Password CLI 和真实的网页引擎，不访问任何账户，也不会弹出窗口。端到端测试使用真实的 [Chrome 和 OpenCLI](https://github.com/Davie521/1PassAgent/blob/v0.1.16/Tests/BrowserE2E/run.mjs)，以及真实的 [Codex](https://github.com/Davie521/1PassAgent/blob/v0.1.16/Tests/CodexE2E/run.mjs)。

项目主体采用 [MIT](LICENSE)。[AuditSuffixes.swift](https://github.com/Davie521/1PassAgent/blob/v0.1.16/Sources/PassAgentCore/AuditSuffixes.swift) 包含 [Public Suffix List](https://publicsuffix.org/list/public_suffix_list.dat) 的 ICANN 规则，保留 [MPL 2.0](https://www.mozilla.org/MPL/2.0/) 许可与来源标注。

用途卡和钥匙串组件部分源自 [op-why](https://github.com/Davie521/op-why)（[MIT](LICENSES/op-why.txt)）。本项目是独立的第三方工具，与 1Password、OpenAI 和 OpenCLI 没有隶属关系。

## 本机条目定位

仓库外的辅助审核页在本机预览服务在线时支持 P 定位条目，O 打开网站首页。离线 HTML 不包含完整条目编号。定位桥使用 `link-account` 校验本机账户，使用 `audit --link-index --unattended` 读取授权目录，两者仅供受信程序通过管道接收。定位信息不得写入日志、导出清单或仓库。实际解锁及条目访问由 1Password 控制。
