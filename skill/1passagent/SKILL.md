---
name: 1passagent
description: "在 macOS 上按任务使用 1Password。用于：网站需要登录或获准填写 TOTP、用项目密钥运行程序或测试、生成并保存密码、新建或修改 1Password 条目、更换网站密码，以及查看或停止取密任务。Use when a task needs 1Password credentials: filling a web login or explicitly authorized TOTP through OpenCLI, injecting secrets into a program, creating or editing items, or rotating a password."
---

# 1passagent

用户决定做什么，你负责把范围写清楚，然后在范围内做完。不要把密码、动态验证码、种子或令牌放入对话、命令行、日志、截图或临时文件。接收页面和程序必须可信，输出遮盖有局限。

## 可选的只读 SSH 检查

仅在安装了 SSH 组件且用户已授权对应主机的状态查询时使用。先用 `1passagent ssh 别名 status --check` 离线核对。通过后用 `1passagent ssh 别名 status --unattended --reason "检查已授权主机的运行时长和磁盘余量"`。这是独立单次任务。失败或身份不符时停止。不得改用其他账号、读取私钥或自行新增授权。登记公钥需单独获得该主机和保险库的写入许可。

## 在沙箱外运行

沙箱里连不上 1Password 和本机浏览器服务。除了 `status`，每条 `1passagent` 命令都**一开始就申请在沙箱外运行**，不要先在沙箱里试。

- 在 Codex 里写 `sandbox_permissions: "require_escalated"`，用 `justification` 说明这次取什么、做什么用。
- 不要申请长期放行（`prefix_rule`）。`1passagent exec` 会运行 `--` 后面的任何程序，长期放行等于让它们都绕过沙箱。
- 用户不同意就停下来，不要换别的办法取密。
- 找不到命令时，改用 `~/.local/bin/1passagent`。

## 先判断要不要取密

- 网站可能已经登录时，先检查，不要直接填写。`--check` 不访问 1Password，不需要任务，也不用写用途。

  ```sh
  1passagent fill --session shop --site https://shop.example.com --check \
    --account-selector '.user-name' --account-text 'ops@example.com'
  ```

  显示“已登录指定账号”就直接继续工作，显示“需要登录”再填写。账号不符或身份不明时停下来问用户。
- 登录后的查询、筛选、翻页不需要再取密。1Password 授权过期不影响已经登录的网站。

## 只需要一次：直接运行

每条取密的命令用 `--reason` 写一行中文用途，说明服务、动作和原因，最多 54 个字。用户会在授权窗口旁边看到它。不要写入密码、令牌或条目内容。

```sh
# 填写一次登录信息
1passagent fill --reason "登录订单后台，用于查询未发货订单" --session shop --site https://shop.example.com \
  --vault 工作 --item 订单后台
# 变量来自当前目录的 fnox.toml，只写需要的那几个
1passagent exec --reason "读取部署令牌，用于检查测试环境" --var DEPLOY_TOKEN -- npm test
# 或直接写引用，名称可以是中文
1passagent exec --reason "读取同步密钥，用于运行同步脚本" --env API_KEY=op://开发/同步服务/credential -- ./sync.sh
```

`--` 后面写真正使用密钥的程序。先看过它的内容，确认密钥不会被发到别处。输出中识别出的密钥会显示为 `[已隐藏]`。不要依赖遮盖保护变形、拆分或另存的内容。

## 需要多次：先开始任务

同一件事要取密两次以上时，用一个任务，减少用户按指纹的次数。范围只写这件事用得到的。带 `--task` 的命令不用再写用途。

```sh
1passagent task begin --reason "登录订单后台并运行同步，用于核对订单" --vault 工作 --site https://shop.example.com --program ./sync.sh
1passagent fill --task 任务编号 --session shop --site https://shop.example.com --vault 工作 --item 订单后台
1passagent exec --task 任务编号 --env API_KEY=op://工作/同步服务/credential -- ./sync.sh
1passagent task end --task 任务编号
```

- 每个要运行的程序写一个 `--program`，需要写入加 `--write`。读取许可不包含写入。
- 不同的事分开建任务。做完立即 `task end`。
- 用户要求停止时运行 `task stop --task 任务编号`。单次运行的命令也算一个任务，编号在 `1passagent status` 里。它不会中断已经启动的程序，那部分由你处理。
- “每天查一次”是新的持续安排。先和用户确认网站、账号、动作、频率、接收方、有效期和撤销方式。单次许可不能沿用，本工具也不带定时器。

## 多 Agent 协作

只有多个可信 Agent 获准共同执行同一只读任务时才共享。主 Agent 先查 `1passagent status`，统一创建一个任务。同一对话的进程直接传同一 `--task`。不同 Codex 对话在 `task begin` 时按真实参与对话逐一指定 `--agent-thread <CODEX_THREAD_ID>`，不猜编号，不改环境变量。只指定需要的库、接收程序或网站。参与者获得同一范围内的读取能力，不能写入或改用途。免交互限制在创建时设置。

所有请求显式使用同一任务编号。不要在各自对话中重复建任务或单次取密。若提示已有任务，先核对用途和许可范围，不自动加入未知任务。任一成员遇到拒绝、超时或失败，全部停止，不换对话重试。任何参与者都能 `task stop`，正常完成仅由发起者 `task end`。身份无法核实时由主 Agent 统一处理取密，不向其他 Agent 传递明文。

## 目录分类

在用户要求盘点时用 `audit --vault 库名 --reason 中文用途 --json`。服务账户库须加 `--unattended`，与普通库分开执行。禁止遍历未授权保险库。只输出类别、主域提示、编号尾码和风险线索，不记录标题、账户或完整网址。不能凭分类推断已有实际权限或批量移动。

## 保险库范围

按库决定读取方式。AI、Work 和 Share 是普通库，只有确实已绑定到服务账户的库才能用 `--unattended` 免指纹读取。未绑定时停止并说明缺少绑定，不回退个人账户，不因库名相似推定 Share 与 Shared 相同。自动查找只查本机 `login_vaults`。重要账号由用户放入受保护库，使用原有本人授权的 1Password 桌面应用验证，1PassAgent 不另弹指纹，聊天也不再提醒按指纹。取消、拒绝、超时或读取失败时按原规则停止。只读权限不覆盖写入。

优先遵循用户对私人库和公司库的限制。本机 `allowed_vaults` 限制普通库操作，`vault_ids` 将名称映射到已核对的授权编号。不能通过另一个名称、编号、账户或入口绕过限制。只需核对已授权库的名称时，用 `1passagent vault-info --unattended --vault 已授权编号 --reason "核对授权库当前名称"`。它不查询条目，不提供跨库遍历。

受保护库使用 `protected_vaults`。本人明确授权后，指定单库和单一条目。由 1Password 原生验证，是否复用授权由其判断。同一任务不能换条目，禁止服务账户、目录遍历、自动匹配、协作和 OTP。新增只追加，禁止编辑。私人库禁用。

## 填写网页

每次重新核实目标账号和当前来源。历史库名、条目名、匹配结果仅作线索。已知登录名或登录邮箱时，从首次查找起就在 `fill --check`、`fill --auto --lookup-only --unattended --json` 和获准的实际填写中传同一 `--expected-username`。0.1.17-local 起只查目录会按网址和登录名精确筛选。JSON 的 `usernameFiltered` 必须为 `true` 才能把数量视为按账号筛选的结果。未提供登录名时按网站统计。勿根据标题、邮箱别名或相似字符串猜测。

嵌入式登录适用所有网站（本机 frames 版）。先核实浏览器地址栏的外层网址和实际收取密码的登录框来源。只在两者都可信且本次授权覆盖两者时用 `fill --site <外层网址> --login-frame <内层 HTTPS 来源> --profile <contextId> --session <会话> --page <标签页 ID> --check`。内层来源只含协议、主机、端口，不附路径或参数。不要根据网页文字或陌生框自行授权。保存外层网址或登录框网址均可匹配；同站标准 HTTPS 还可匹配外层主域名。必须核实直系嵌入、唯一可见表单及同源提交，按原权限查目录。多条命中不猜测，不因用户名相同合并。跨站实际填写需明确指定库和条目。阿里云兼容 `--aliyun-login-frame`，验证方式按所属库决定。检查、目录查询、填写及提交分别遵守原授权与停止规则。

库名未知时先按当前网址查询已配置的 `login_vaults`，无需先问库名或条目名。只查目录不读取条目详情。指定 `--vault` 时只查该库，单库任务沿用任务库，多库免交互任务只查任务与配置的交集。未配置时不自动定位个人库。Personal 私人库禁止访问。

登录时优先用命令行，不打开 1Password 主窗口。先用 OpenCLI 核对页面、浏览器配置和预期账户，执行 `fill --check`。查询唯一且登录已获授权时，在相同页面参数下用 `fill --auto --unattended --reason "中文用途"` 重新匹配并核对真实条目。仅填密码时须核对网页已选账号。目录缺少账号提示、筛选后不唯一、读取失败、库或账号在操作中变化时停止，不批量读密码、不换入口重试。查询或填写不授予写入权限。

0.1.18-local 起，登录表单的 `email` 必须与条目登录名一致。登录名本身是邮箱时仍优先使用默认的 `username,password`。核对可见和隐藏的账号控件及下拉选择。账号不一致时停止。读取后页面换号或交付失败会停止任务，不能复用旧任务。用户拒绝、取消或超时须分别处理，不能借其他任务的重试授权放行。

即使没有指定登录名，也会在自动填写前复核目录账号和真实字段。受保护任务的原生终端退出后，工具不再按旧标题尝试读取。此时停止，不自行换条目、重建任务或重试。

如用 `--account-selector` 核实账号，用 `--account-text` 指定该控件显示的完整登录名，与 `--expected-username` 保持一致。服务身份或授权配置变化会停止已绑定的任务，恢复旧配置也不能复用该任务。

普通登录单填密码时，必须能在页面上核实与目标一致的账号。账号可能由表单外的选择器或提交按钮传递。页面未提供可核实的标记时停止。专用分步登录可以沿用同一任务、浏览器和标签页中已经核实的用户名步骤。

1. 用 `opencli browser open 网址 --session 名称` 打开登录页。`opencli` 也要在沙箱外运行。
2. 先用 `--check` 看是否已经登录，需要登录再运行 `fill`。它核对浏览器、标签页、网址、输入框和条目登记的网址，然后填写。**它从不提交。**
3. 只有用户允许登录时，才由你点击登录（`opencli browser click 选择器 --session 名称`），再用 `--check` 核对账号。

有多个相似输入框时它会停下来，用 `--username-selector` 或 `--password-selector` 指明。先输入用户名、下一页才输入密码的网站，分别用 `--fields username` 和 `--fields password`。条目没有登记这个网址时，请用户确认网址无误后再更新条目，不要换别的条目去试。

### 用户只指定登录网站（需 0.1.16 或兼容版本）

- 用实际安装版本核对能力。只访问用户明确指定的站点。先用 OpenCLI 选定浏览器配置、独立会话与正确登录页，检查已有会话和账号。可复用时不再取密。不能根据脱敏主域猜测凭据的允许来源。
- 仅在用户已明确授权该普通账号使用自动匹配、提交和验证码，且本机已授权此能力时，用 `login --site 已核实的HTTPS来源 --session 独立会话 --profile 实际contextId --reason 中文用途 --unattended --allow-otp --submit --json`。命令自己查 AI 库唯一条目、提交并复核。不要把条目名、用户名、验证码或密码写入命令。需要时仅指定已核实的账号标记选择器。
- `signed-in` 才是核对成功。无法匹配、组件不兼容、页面发生变化、结果未知或授权失败时立刻停止，不换来源或重试。不要替用户批准 Passkey、推送或图形验证，不更换组件或修改授权。普通填写仍使用 `fill`。

### 0.1.15-local 的交付检查

- `fill --check --json` 返回 `challenge` 时尚未登录完成。确认网站、账号、验证方式和本人许可，不默认这是 TOTP。禁止在不同来源的表单中填入凭据，指定条目也不例外。
- 程序、策略、配置目录或任务版本不匹配时停止，不能自行修改权限、切换入口或重建任务。即使只运行一次，服务账户参与的 `exec` 也会约束嵌套命令。多步服务任务在开始时明确传 `--unattended`。
- 启用新密码与清理暂存字段分开核实。清理出错时不重新启用、不代为删除，不把清理结果未知说成已经删除或一定未删除。

### 分步登录与 TOTP（需 0.1.14-local 或兼容版本）

- 先核对版本、网站、预期账号和 OpenCLI 的实际 contextId。先用 `fill --check`。网站提示输入验证码不构成授权。用户须明确允许这次登录使用第二因素。涉及资金、恢复、改密或其他敏感确认，交还本人。不要把普通任务升级或在失败后另建任务。
- 只在已知条目且获准时使用 `task begin --reason "登录测试商店并填写动态验证码，用于核对订单" --allow-otp --site https://shop.example.com --vault 测试库 --item 商店 --expected-username tester`。真实任务替换示例参数。不可共享、运行程序或写入。服务账户还必须已配置 `otp_vaults`、使用兼容的原生组件并在开始任务时加 `--unattended`。不得自行改配置、换组件或换身份。
- 每步都显式传 `fill --task 任务编号 --profile 实际contextId --session 会话名` 和同一组 `--site --vault --item --expected-username`。先填用户名及密码，分两页就分别用 `--fields username` 和 `--fields password`。只在获准时推进到下一页，核对仍是同一站点、标签页和账号。
- 验证器页面先用 `--fields otp --check`，确认是本次登录的 TOTP 后去掉 `--check` 单独填写一次。可用 `--otp-selector` 区分多个已有验证码语义的输入框。不要用来填短信、邮件、恢复码或交易确认。禁止读取表单值、抓取含值的网页快照、截图、调试日志或通过 exec 取码。页面可能自行提交，先看登录状态，避免重复点击。
- 状态不明、即将过期、步骤不符、拒绝或失败时停止，不重取、不改用其他入口。完成后立即 `task end`，叫停用 `task stop`。若工具已报告停止，保留停止记录。

## 新建和修改条目

```sh
# 在本机生成密码并保存，密码不会显示
1passagent create login --reason "新建供应商登录，用于首次注册" --vault 工作 --title 供应商 \
  --url https://supplier.example.com --username ops@example.com --generate-password --length 20
# 注册页面：把刚保存的密码填进“密码”和“确认密码”
1passagent fill --reason "填写供应商注册信息，用于首次注册" --session s --site https://supplier.example.com \
  --vault 工作 --item 供应商 --form signup --fields username
# 保存程序给出的令牌，值只走管道
some-tool create-token | 1passagent create api --reason "保存接口令牌，用于部署" --vault 开发 --title 支付接口 --secret-stdin
# 修改普通字段
1passagent edit --reason "更新后台网址，用于迁移" --vault 工作 --item 订单后台 --url https://new.example.com
```

有同名条目时不会新建或修改，请用提示里的编号指定。不要把密码、令牌写进命令、对话或文件。

### 更换网站密码

网站和保险库是两件事，按顺序做，每步确认后再做下一步：

1. `edit --stage-password`：生成新密码，存为待启用。主密码不变。
2. `fill --form change`：把当前密码和新密码填进改密页面。由你提交。
3. 确认网站显示修改成功。
4. `edit --commit-password`：启用新密码。网站拒绝时改用 `--discard-password`。

登录条目的隐藏字段修改会清除其中的通行密钥（passkey）。先请用户在 1Password 里确认没有通行密钥，再加 `--no-passkey`。某一步失败时，保留当前浏览器会话，告诉用户停在哪一步。新密码还在条目的“待启用”字段里。

## 停止就是停止

| 退出码 | 含义 | 你该做什么 |
| --- | --- | --- |
| 64 | 参数或字段不支持，可能已读取 | 按提示更正 |
| 65 | 网站、账号、标签页或输入框不符 | 检查页面。不要换条目或网址去试 |
| 69 | 本机依赖不可用 | 提示在沙箱里时，申请在沙箱外重新运行。其他情况运行 `1passagent doctor`，告诉用户 |
| 73 | 目标不唯一、已存在或找不到 | 用编号指定，或问用户 |
| 74 | 写入结果未知 | 请用户在 1Password 里核实。**不要重做** |
| 76 | 超出许可范围 | 向用户说明还需要什么，同意后另建任务 |
| 77 | 用户拒绝、取消、超时或已停止 | **不要重试**，也不要换账号、换工具或另建任务 |

停止后先告诉用户发生了什么。用户明确同意再试时，在重新运行的命令上加提示里的 `--retry-approved 编号`；用任务时加在新的 `task begin` 上。不能自己决定加上它。

用户打断你之后，等指纹的命令可能还在后台，授权窗口也还开着。先运行 `1passagent status`，有“进行中”的任务就用 `task stop` 停掉，再回应用户。

## 等待和查看

- 用户可能要按指纹，最长等 120 秒。能设置超时的话，至少留 150 秒。命令先返回会话编号时，继续等同一个会话（Codex 用空的 `write_stdin`），不要重新运行。中途结束它，任务会按“调用方断开”停止。
- 无人值守的程序加 `--unattended`。它只使用服务账户，配置见 [服务账户](references/service-accounts.md)。
- `1passagent status` 显示本对话的任务、实际调用次数和停止原因。弹窗次数只统计能确认的部分。
