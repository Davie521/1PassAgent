# 1PassAgent

Lets coding agents such as Codex use 1Password one task at a time: fill web logins, hand secrets to programs, generate and rotate passwords. Values never appear in the chat, on a command line or in a log. One refusal stops the whole task.

[中文](README.md) · [Codex skill](skill/1passagent/SKILL.md) · [Security](SECURITY.md) · [Evaluation (Chinese)](docs/evaluation.md) · [MIT](LICENSE)

> **Status: 0.1.1.** Tests against a simulated vault, a real browser and the real Codex program pass. Authorization prompts from a real 1Password account have **not** been tested yet. Try it with a dedicated test item first. Command output and the skill are in Chinese.

## What it does

- **Does not read when it does not have to.** If the site is already signed in to the expected account, 1Password is not contacted.
- **Reads once.** Username and password of one item, two variables with the same reference, or ten identical concurrent requests in one task cost one CLI call.
- **Checks before filling, never submits.** Scheme, host, port, tab, input types and the websites stored in the item must all match.
- **A refusal is final.** Queued requests are cancelled, with no retry and no other account. A new task in the same chat is refused until the user agrees.
- **Tasks stay apart.** Each task has its own process and terminal. Both disappear with it, and no value is kept.

When a new 1Password prompt clearly belongs to a task, a card next to it shows the purpose, project, vault, item and recipient. Approval stays entirely in 1Password.

## Install

Requires macOS 13 or later and the [1Password CLI](https://www.1password.dev/cli/get-started) with [app integration](https://www.1password.dev/cli/app-integration) turned on. Filling web pages also needs [OpenCLI](https://github.com/jackwener/opencli) and its Chrome extension.

```sh
gh release download -R Davie521/1PassAgent -p '*.zip'
unzip 1passagent-*-macos.zip && cd 1passagent-*-macos
./scripts/install.sh
1passagent doctor
```

Or build from source with Xcode 16 or later: clone the repository and run `./scripts/install.sh`. Files go to `~/.local` and `~/.agents/skills`, which Codex reads, without sudo. `--rollback` returns to the previous version and `--uninstall` removes the program. Binaries are not notarized.

### In Codex

Name the skill in your message, for example `$1passagent sign in to the shop admin and list unshipped orders`. Since 0.176, Codex shows the model only the names of skills, not their descriptions. To leave the name out, add a line to `~/.codex/AGENTS.md`: “Use the 1passagent skill when a site needs a login, a program needs a secret, or a password has to be saved or changed.”

Codex asks before it runs a command outside its sandbox. Allow it once only: a permanent rule for `1passagent exec` would let any program it starts bypass the sandbox. Stopping a turn in Codex does not stop a command that is waiting for your fingerprint, so cancel the 1Password window too.

## Use

```sh
1passagent exec --reason "读取部署令牌，用于检查测试环境" --var DEPLOY_TOKEN -- npm test
1passagent fill --session shop --site https://shop.example.com --reason "登录订单后台，用于查询订单" --vault Work --item "Shop admin"
1passagent create login --reason "新建供应商登录，用于首次注册" --vault Work --title Supplier --generate-password
```

`--reason` is one line of Chinese, up to 54 characters, because it is written for the person at the fingerprint sensor. Use `task begin`, `task end` and `task stop` to share one permission between several commands. `status` shows what happened and `doctor` checks the installation offline. No command prints a password.

To rotate a website password, the new one is first stored as pending, then filled into the site's form, and becomes the main password only after the site has accepted it. A failure at any point never loses it.

## Development

`swift build --build-tests && swift test --skip-build --parallel` runs everything against a simulated CLI and a real web engine. No account is used and no window opens.

The purpose card and keychain helper derive in part from [op-why](https://github.com/Davie521/op-why) ([MIT](LICENSES/op-why.txt)). This is an independent project, not affiliated with 1Password, OpenAI or OpenCLI.
