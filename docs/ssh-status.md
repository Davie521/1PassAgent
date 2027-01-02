# 只读 SSH 状态检查

可选的 macOS 构建支持为指定 Mac 登记一把独立的 Ed25519 密钥。客户端只能请求 `1passagent-status-v1`。成功回执只含主机别名、运行秒数和系统盘总量、可用容量（KiB）。普通 SSH、Git 和桌面 1Password 的验证方式保持不变。

## 构建与验证

在可信的源码目录中构建。需要 macOS 13+、Swift 5.9+ 和 Go 1.26+。登记和测试另需可在隔离模式下导入 `cryptography` 的 Python 3。首次构建可能需要下载 Go 模块。普通 Swift 构建不需要 Go，SSH 功能默认关闭。

```sh
scripts/test-ssh.sh
scripts/build-ssh.sh release
```

测试以模拟服务账户、临时密钥、回环 SSH 服务及临时主目录验证握手、身份检查、错误处理、受限命令和公钥登记。它不会调用真实保险库或在远程机器上写入。构建脚本为当前平台编译专用客户端，将其摘要写入忽略提交的生成文件，随后编译 Swift 程序。不要单独替换已绑定的客户端。

确认升级授权且现有任务已结束后，可用 `scripts/install.sh --from .build/ssh/release --no-skill` 安装。默认安装目录为 `~/.local`。安装与登记是两个独立操作，安装不会发放访问权。

## 登记前核对

- 获得用户对具体主机、远端用户名、普通库、服务账户和长期只读权限的明确许可。不要复用日常私钥。
- 只支持已配置的 Mac，使用可信 SSH 配置中的别名、IPv4 直连、22 端口和已核实的 Ed25519 主机公钥。首次登录通过既有 1Password SSH 代理。远端账号须支持 sh、bash 或 zsh，并拥有权限为 700 的 .ssh 目录。
- 普通库 AI 或 Work 必须已通过 `vault_ids` 和 `allowed_vaults` 绑定到唯一的只读服务身份。受保护库、个人账户回退和旧版兼容组件都不能用于自动读取。
- 服务账户能读取这个专用私钥。只将它用于明确的低权限用途。信任边界包括本机同一用户的进程、SSH 服务配置和远端用户的启动脚本。锁定 1Password 不会撤销服务账户权限。

先用 `python3 -I scripts/enroll_status.py --self-test` 检查本机命令限制。以下登记示例使用占位值，执行会写入保险库和指定主机。

```sh
python3 -I scripts/enroll_status.py --alias demo-mac --expected-user operator \
  --vault AI --service example-service --write-status-only
```

登记器先核对库名、已有信任记录和远端身份。它用一次写任务将新私钥通过管道交给 `1passagent create api`，保存为 API 凭据的隐藏字段。首次写入和原有 SSH 登录可能需要本人批准。远端仅追加一行带 `restrict` 和固定命令的公钥，禁止交互终端和转发。登记器回读后关闭原连接，使用新身份独立核实结果。

## 日常查询

```sh
1passagent ssh demo-mac status --check
1passagent ssh demo-mac status --reason "读取测试机运行时长及磁盘余量" --unattended --json
```

第一条只核对本地登记和程序。实际连接要求独立的单次任务和可识别的对话或终端。任务进程在交付前复核登记、程序和授权，将专用密钥经匿名管道交给已绑定的客户端。密钥不作为参数、环境变量或返回值传递。进程内可能存在短期副本。状态请求失败时停止，不重试或切换身份。

## 故障与撤销

登记文件在 `~/.1passagent/ssh/` 下，包含条目引用和公钥。若出现未完成的登记、主机密钥变化、写入超时或同名冲突，先核实现有条目、登记和远端授权，不要重复写入。跨设备操作不具备原子性。

撤销时先核实并移除远端对应的受限公钥行，保留其他公钥。再根据明确授权处理本机登记和保险库条目。软件回退和退出桌面应用都无法撤销远端已登记的公钥。
