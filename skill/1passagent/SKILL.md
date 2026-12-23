---
name: 1passagent
description: "在 macOS 上按任务使用 1Password。用于：网站需要登录、用项目密钥运行程序或测试、生成并保存密码、新建或修改 1Password 条目、更换网站密码，以及查看或停止取密任务。Use when a task needs 1Password credentials: filling a web login through OpenCLI, injecting secrets into a program, creating or editing items, or rotating a password."
---

# 1passagent

用户决定做什么，你负责把范围写清楚，然后在范围内做完。密码不会出现在任何命令的输出里，也不要尝试让它出现。

## 先判断要不要取密

- 网站可能已经登录时，先检查，不要直接填写。`--check` 不访问 1Password，也不需要任务。

  ```sh
  1passagent fill --session shop --site https://shop.example.com --check \
    --account-selector '.user-name' --account-text 'ops@example.com'
  ```

  显示“已登录指定账号”就直接继续工作。账号不符或身份不明时停下来问用户。
- 登录后的查询、筛选、翻页不需要再取密。1Password 授权过期不影响已经登录的网站。

## 只需要一次：直接运行

每条命令用 `--reason` 写一行中文用途，说明服务、动作和原因，最多 54 个字。用户会在授权窗口旁边看到它。不要写入密码、令牌或条目内容。

```sh
# 变量来自当前目录的 fnox.toml，只写需要的那几个
1passagent exec --reason "读取部署令牌，用于检查测试环境" --var DEPLOY_TOKEN -- npm test
# 或直接写引用，名称可以是中文
1passagent exec --reason "读取同步密钥，用于运行同步脚本" --env API_KEY=op://开发/同步服务/credential -- ./sync.sh
```

`--` 后面写真正使用密钥的程序，并先确认它可信。输出里的密钥会显示为 `[已隐藏]`。

## 需要多次：先开始任务

同一件事要取密两次以上时，用一个任务，减少用户按指纹的次数。范围只写这件事用得到的。

```sh
1passagent task begin --reason "登录订单后台，用于查询未发货订单" --vault 工作 --site https://shop.example.com
1passagent fill --task 任务编号 --session shop --site https://shop.example.com --vault 工作 --item 订单后台
1passagent task end --task 任务编号
```

- 运行程序加 `--program 程序名`，需要写入加 `--write`。读取许可不包含写入。
- 不同的事分开建任务。做完立即 `task end`。
- 用户要求停止时运行 `task stop`。它不会中断已经启动的程序，那部分由你处理。
- “每天查一次”是新的持续安排。先和用户确认网站、账号、动作、频率、接收方、有效期和撤销方式。单次许可不能沿用，本工具也不带定时器。

## 填写网页

1. 用 `opencli browser open 网址 --session 名称` 打开登录页。
2. 运行 `fill`。它核对浏览器、标签页、网址、输入框和条目登记的网址，然后填写。**它从不提交。**
3. 只有用户允许登录时，才由你点击登录，再用 `--check` 核对账号。

有多个相似输入框时它会停下来，用 `--username-selector` 或 `--password-selector` 指明。先输入用户名、下一页才输入密码的网站，分别用 `--fields username` 和 `--fields password`。条目没有登记这个网址时，请用户确认网址无误后再更新条目，不要换别的条目去试。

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
| 64 | 参数有误，没有访问 1Password | 按提示更正 |
| 65 | 网站、账号、标签页或输入框不符 | 检查页面。不要换条目或网址去试 |
| 69 | 本机依赖不可用 | 运行 `1passagent doctor`，告诉用户 |
| 73 | 目标不唯一、已存在或找不到 | 用编号指定，或问用户 |
| 74 | 写入结果未知 | 请用户在 1Password 里核实。**不要重做** |
| 76 | 超出许可范围 | 向用户说明还需要什么，同意后另建任务 |
| 77 | 用户拒绝、取消、超时或已停止 | **不要重试**，也不要换账号、换工具或另建任务 |

停止后先告诉用户发生了什么。用户明确同意再试时，新命令加上提示里的 `--retry-approved 编号`。不能自己决定加上它。

## 运行环境

- 取密时用户可能需要按指纹，最长等 120 秒。给命令留出至少 150 秒，不要中途结束它，否则任务会按“调用方断开”停止。
- 需要在沙箱外运行，因为要访问主目录、1Password 应用和本机浏览器服务。按正常流程请求许可。
- 无人值守的程序加 `--unattended`。它只使用服务账户，配置见 [服务账户](references/service-accounts.md)。
- `1passagent status` 显示本对话的任务、实际调用次数和停止原因。弹窗次数只统计能确认的部分。
