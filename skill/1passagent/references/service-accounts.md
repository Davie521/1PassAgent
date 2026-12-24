# 服务账户

服务账户是单独授权给自动化程序的身份。它读取时不需要按指纹，因此只给它必要保险库的只读权限。

**先得到用户明确同意。** 创建服务账户、选择保险库和保存令牌都由用户决定。本工具不会创建服务账户，也不会扩大权限。锁定 1Password 应用不会撤销它，停用时要在 1Password 网站上撤销。

## 配置

1. 用户在 1Password 里创建服务账户，只授予指定保险库的 `read_items`，并把令牌存进该账户读不到的私人保险库。
2. 把令牌从管道存入本机登录钥匙串，名称只用英文字母、数字和短横线。不要显示或手动键入令牌。

   ```sh
   op read --no-newline "op://Private/CI service account/credential" | ~/.local/share/1passagent/keychain/1passagent-keychain --store ci
   ```

   `op read` 的引用不接受中文名称。名称含中文时，请改用条目和字段的编号。
3. 在 `~/.1passagent/config.json`（权限 600）里写明哪些保险库归它读取。名称不区分大小写。引用里可能写编号时，把保险库编号也列进去。配置了服务账户后，没列出的编号会被拒绝，因为无法判断它是不是同一个保险库。

   ```json
   { "service_accounts": [{ "name": "ci", "vaults": ["Automation"] }] }
   ```
4. 运行 `1passagent doctor`，确认钥匙串里有令牌。这一步不访问 1Password。

## 行为

- 匹配的保险库自动使用服务账户，其他保险库仍由个人账户授权。写入始终使用个人账户。
- 加上 `--unattended` 后，没有匹配就直接停止，个人账户请求为零。
- 服务账户失败后不会改用个人账户。
- 令牌只交给官方签名的 1Password CLI，而且只用于读取。登录钥匙串里的令牌对同一 macOS 用户的其他程序并非绝对隔离，所以权限要尽量小。
- 升级时默认不更换钥匙串组件，因为 macOS 把访问权限绑定在具体的程序文件上。用 `--replace-keychain` 换过之后，旧令牌读不出来，要先 `--remove` 再 `--store` 重新保存。

删除：`1passagent-keychain --remove ci`，再到 1Password 网站撤销令牌。
