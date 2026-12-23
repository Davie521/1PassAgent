# 真机验收清单

自动测试用的是模拟保险库。下面这些只有在装有 1Password 的 Mac 上、由你本人按指纹才能确认。大约需要十五分钟。

**只用测试数据。** 在 1Password 里新建一个保险库 `1PA-Test`，放一个 API 凭据条目 `Demo`，字段 `credential` 填 `not-a-secret-123`。不要用真实条目。现有的 op-why、fnox-why 和 opencli-fill 保持不变。

准备：安装后运行 `1passagent doctor`，前四项应为“正常”。每一步都数一下**实际弹出的授权窗口**，再和 `1passagent status` 对照。

| # | 操作 | 应该看到 |
| --- | --- | --- |
| 1 | `1passagent exec --reason "读取测试凭据，用于真机验收" --env T=op://1PA-Test/Demo/credential -- /bin/sh -c 'echo ${#T} $T'` | 弹出 1 次授权，用途卡在旁边。批准后输出 `16 [已隐藏]` |
| 2 | 再运行一次第 1 步 | 新任务用新终端，1Password 会再次要求授权 |
| 3 | `task begin --reason "连续读取测试凭据，用于真机验收" --vault 1PA-Test --program /usr/bin/true`，再用 `exec --task 编号 … -- /usr/bin/true` 连续运行 3 次 | **3 次合计只弹 1 次。这是最需要确认的一项** |
| 4 | 在第 3 步的任务里等 11 分钟，再运行一次 | 需要重新授权，任务仍然有效 |
| 5 | 新开一个对话或终端标签，运行第 1 步，在弹窗上点取消 | 退出码 77，提示不要重试，没有第二个弹窗 |
| 6 | 在同一处再次运行第 5 步的命令 | 直接被拦下，没有弹窗。加上提示里的 `--retry-approved` 后可以继续 |
| 7 | 锁定 1Password，再在第 3 步的任务里运行 | 要求解锁或授权。取消后任务停止 |
| 8 | `create login --reason "新建测试登录，用于真机验收" --vault 1PA-Test --title Demo2 --username tester --url https://example.com --generate-password` | 条目出现在应用里，用户名、网址齐全，密码 24 位。命令输出里没有密码 |
| 9 | `edit --reason "修改测试条目，用于真机验收" --vault 1PA-Test --item Demo2 --replace-password --no-passkey`，在应用里查看历史记录 | 只有密码改变，旧密码在历史记录里 |
| 10 | 对 Demo2 先运行 `edit … --stage-password --no-passkey`，看一眼条目，再运行 `edit … --commit-password --no-passkey` | 启用前主密码不变；启用后“待启用”字段消失，其他字段不变 |
| 11 | 有服务账户时：配置 `1PA-Test` 后用 `--unattended` 运行第 1 步 | 没有弹窗，也没有用途卡 |
| 12 | 结束所有任务后运行 `pgrep -fl __broker` | 没有输出 |

第 3 步如果每次都弹窗，说明终端复用在你的系统上没有生效。请不要切换默认工具，并[提交问题](https://github.com/Davie521/1PassAgent/issues)，只写 macOS、1Password 和 CLI 的版本以及弹窗次数。

完成后删除 `1PA-Test` 保险库。
