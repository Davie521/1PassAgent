# 1PassAgent

Lets coding agents such as Codex use 1Password one task at a time: fill web logins, hand secrets to programs, generate and rotate passwords. The tool minimizes exposure in chat, arguments and logs. Trust the destination first. One refusal stops the whole task.

[中文](README.md) · [Codex skill](skill/1passagent/SKILL.md) · [Security](SECURITY.md) · [Evaluation (Chinese)](docs/evaluation.md) · [Changelog (Chinese)](CHANGELOG.md) · [MIT](LICENSE)

[Optional SSH status checks](docs/ssh-status.md) report uptime and disk space for enrolled Macs. Build the client separately and authorize each enrollment.

> **[Download 1PassAgent v0.1.16](https://github.com/Davie521/1PassAgent/releases/tag/v0.1.16)** · Universal binary for macOS 13+ on Apple silicon and Intel. Automatic submission is off by default. Tests against a simulated vault, a real browser and the real Codex program pass. Authorization prompts from a real 1Password account have **not** been tested yet. Try it with a dedicated test item first. Command output and the skill are in Chinese.

## What it does

- **Does not read when it does not have to.** If the site is already signed in to the expected account, 1Password is not contacted.
- **Reads once.** Username and password of one item, two variables with the same reference, or ten identical concurrent requests in one task cost one CLI call.
- **Ordinary `fill` never submits.** Scheme, host, port, tab, input types and the websites stored in the item must all match.
- **A refusal is final.** Queued requests are cancelled, with no retry and no other account. A new task in the same chat is refused until the user agrees.
- **Tasks stay apart.** Each task has its own process and terminal. Both disappear with it, and no value is kept.

When a new 1Password prompt clearly belongs to a task, a card next to it shows the purpose, project, vault, item and recipient. Approval stays entirely in 1Password.

## Website-only login (0.1.16)

With explicit user approval, the new `login` command matches a unique item by exact HTTPS origin, submits a supported same-origin POST login and an optional authenticator step, then verifies the visible account. It requires an isolated OpenCLI session, a profile context ID and all three flags `--unattended --allow-otp --submit`. No item name or username is required. The command is disabled by default and requires a separate `automatic_login_vault` opt-in, a pinned AI vault, compatible native service identity and all relevant allowlists. See [setup and limitations](README.md). It cannot approve a passkey, solve a CAPTCHA or handle arbitrary sign-in flows.

## Upgrading from v0.1.1

Finish active tasks before upgrading or rolling back. The installer keeps the existing keychain helper by default. Older helpers may lack support for directory queries and TOTP. Before replacing a helper, obtain explicit consent and ensure that the service token can be restored. Older records remain visible and stoppable. New reads require the policy digest created at task start. A change to local settings, the CLI configuration directories or the authorized executable invalidates further delivery. The executable must be owned by the user or root and cannot be group- or world-writable.

One-shot tasks remain active through browser delivery or process launch. Stopping cannot recall a request already sent. Service-backed execution carries the unattended restriction into nested calls. Declare `--unattended` at task creation for multi-step service work. All fills reject cross-origin form targets. A `challenge` result from `fill --check --json` means verification is pending. Never infer consent to use a second factor from this status. If the password cleanup receipt is uncertain or still contains the staged field, verify both states before any further action.

## Opt-in TOTP sign-in

Get explicit consent for the second factor. Start a dedicated `task begin --allow-otp --reason "登录测试商店并填写动态验证码" --vault Test --site https://shop.example.com --item Shop --expected-username tester`. Use the same vault, HTTPS origin, item and username on every `fill`, plus the explicit task, OpenCLI session and profile context ID. Check first with `--check`. Fill username and password together or separately, then use `--fields otp --check` and `--fields otp` on the same tab. End the task promptly. See the [step-by-step example](README.md).

The broker delivers directly to a single marked field. A selector can disambiguate OTP inputs. It never clicks submit, though a site may submit on input. Only one attempt within 180 seconds of password fill is allowed. The item must have one TOTP URI with 6 or 8 digits and a 30 or 60 second period. No sharing, auto-discovery, programs or writes. Never inspect the filled value. Consent is a workflow requirement. The CLI may reuse biometric authorization. Keep an independent factor for sensitive accounts.

Service accounts require a compatible native helper, a separate `otp_vaults` opt-in and `--unattended` at task creation. Actual service-account OTP behavior needs device verification. Ordinary `exec` now reads typed items, refuses OTP fields and strips ambient 1Password authentication variables. Multiple items may require more calls. The broker may briefly see unrelated fields. See [isolation design](docs/credential-isolation.md) and [review](docs/security-review.md).

## Site identification (0.1.13-local)

Directory audits use the ICANN section of the [Public Suffix List](https://publicsuffix.org/list/) for numeric domains and regional suffixes. For records without a public site, local rules translate protocol, path and port hints into fixed labels. No device is contacted. Login checks still require an exact origin match.

## Local vault policy (0.1.6-local)

Set `allowed_vaults` to restrict all item reads and writes and disable personal discovery. Use `vault_ids` to pin names to authorized service vault IDs. `vault-info --unattended --vault <id>` checks the current name without listing items. The service account still determines actual access.

## Vault-based authentication (local build)

When protected vaults are configured, ordinary reads require a bound service account. Missing bindings stop the operation. Protected reads use a single named item and native 1Password desktop authorization. The desktop app controls session reuse. Retire old tasks and remove the legacy `--important` flag before upgrading. Items stay in their current vaults.

## Fresh login matching

Automatic login lookup queries the currently authorized vaults on each request. A named vault stays pinned. The broker checks the returned vault, item ID, URL, directory version when present, and the expected username when supplied. It stops on mismatches. The CLI and newly built native helper set `OP_CACHE=false`. Check independently installed helpers before relying on that setting.

## Embedded password forms (local build)

For an approved pair of HTTPS origins, specify the outer site with `--site` and the verified receiving origin with `--login-frame`. Pin `--profile`, `--session` and `--page` and run `fill --check` first. Either saved origin can match. Standard HTTPS origins on the same registrable site can also match the saved root domain. Each item counts once. Different sites require an explicit vault and item to fill. The broker rechecks the live frame before lookup and delivery. Aliyun uses the same vault policy.

## Service account discovery (0.1.4-local)

Set `login_vaults` to explicit service-backed vault names. If the vault is unknown, start with `fill --lookup-only --unattended` to count exact origin matches without reading fields or filling forms. For an authorized unattended login, omit the vault and item from `fill --unattended`; it reads only a unique match. There is no personal account fallback.

## Login discovery (0.1.3-local)

Use `fill --auto` for same-origin login forms. An explicit vault or single-vault task limits the search to that vault. Otherwise the search uses configured login vaults, intersected with the authorized scope for unattended multi-vault tasks. An unconfigured search stops without discovering a personal vault.

Use the same `--expected-username` for the check, directory lookup and authorized fill. The directory count uses an exact, case-sensitive match on the Login subtitle after checking the origin. JSON reports `usernameFiltered` and `matches` without account names. Missing account hints stop the search. A fill repeats discovery and checks the actual username on the unique item before delivery. A password-only form with a preselected account must match the expected username. A reusable protected task stays bound to one item, including its resolved vault and item IDs. End existing tasks before upgrading. Submission remains separate.

HTTP is accepted for loopback and literal RFC 1918 private IPv4 addresses. The item URL must explicitly use `http://` and match the host and port. HTTP itself does not encrypt credentials.

In 0.1.18-local, a sign-in form using `--fields email,password` requires the item's email to match its actual username. Keep the default `username,password` when the username itself is an email address. The form check includes identifiable hidden fields, account selectors and controls associated using the HTML `form` attribute. If the account changes during delivery, the task stops. Reuse returns 77 without another read. Each separate refusal or timeout requires its own retry approval.

Automatic fills compare the fresh directory username with the actual item even without an explicit target or directory version. Once a protected task has bound an item, losing its native terminal ends further access. A restarted worker stops before reading by title.

For ordinary logins, select a marker containing just the login name. Its `--account-text` must agree with `--expected-username` and supplies the target if the latter is omitted. A detected change to the task's service identity or policy stops the task even if the original settings are later restored.

Account checks include unlabeled prefilled fields, phone numbers and explicitly selected hidden controls. An unrelated prefilled value on a complex form may conservatively prevent filling. Verify the form before proceeding.

A selected account must have a nonempty value consistent with its displayed label. A password-only fill with an explicit account selector requires a matching marker, including when it is outside the form or in an open shadow root.

Ordinary password-only filling requires evidence of the target account on the page. Detached controls and account-bearing submit buttons also participate in verification. The dedicated multi-step flow can use the verified username step bound to its own task and tab.

Conflicting accessible labels also prevent delivery. Within a protected multi-field read, use an identical spelling of the vault and item for every reference, including case.

## Shared read-only tasks (local build 0.1.2-local)

For one authorized task, the owner can pass `--agent-thread <CODEX_THREAD_ID>` once per additional trusted Codex thread to `task begin`. Specify the vault and allowed program or site. All participants use the same `--task` ID. Concurrent identical reads share one call. Overlapping tasks for the same vault are refused. Only the owner ends the task, any participant can stop it, and denials and timeouts are remembered across participants. Thread IDs prevent accidental reuse, not malicious access by the same OS user.

## Install

Requires macOS 13 or later and the [1Password CLI](https://www.1password.dev/cli/get-started) with [app integration](https://www.1password.dev/cli/app-integration) turned on. Filling web pages also needs [OpenCLI](https://github.com/jackwener/opencli) and its Chrome extension.

```sh
gh release download v0.1.16 -R Davie521/1PassAgent -p '1passagent-v0.1.16-macos.zip*' &&
shasum -a 256 -c 1passagent-v0.1.16-macos.zip.sha256 &&
unzip 1passagent-v0.1.16-macos.zip &&
cd 1passagent-v0.1.16-macos &&
./scripts/install.sh &&
1passagent doctor
```

Or build from source with Xcode 16 or later: clone the repository and run `./scripts/install.sh`. Files go to `~/.local` and `~/.agents/skills`, which Codex reads, without sudo. `--rollback` returns to the previous version and `--uninstall` removes the program. Rollback does not restore the keychain helper. Binaries are ad hoc signed and have not been notarized by Apple.

### In Codex

Name the skill in your message, for example `$1passagent sign in to the shop admin and list unshipped orders`. Since 0.176, Codex shows the model only the names of skills, not their descriptions. To leave the name out, add a line to `~/.codex/AGENTS.md`: “Use the 1passagent skill when a site needs a login, a program needs a secret, or a password has to be saved or changed.”

Codex asks before it runs a command outside its sandbox. Allow it once only: a permanent rule for `1passagent exec` would let any program it starts bypass the sandbox. Stopping a turn in Codex does not stop a command that is waiting for your fingerprint, so cancel the 1Password window too.

## Use

```sh
1passagent exec --reason "读取部署令牌，用于检查测试环境" --var DEPLOY_TOKEN -- npm test
1passagent fill --session shop --site https://shop.example.com --reason "登录订单后台，用于查询订单" --vault Work --item "Shop admin"
1passagent create login --reason "新建供应商登录，用于首次注册" --vault Work --title Supplier --generate-password
```

`--reason` is one line of Chinese, up to 54 characters, because it is written for the person at the fingerprint sensor. Use `task begin`, `task end` and `task stop` to share one permission between several commands. `status` shows what happened and `doctor` checks the installation offline. Output masking cannot cover arbitrary transformations or side effects.

To rotate a website password, the new one is first stored as pending, then filled into the site's form, and becomes the main password only after the site has accepted it. Verify uncertain writes before taking further action.

## Development

`swift build --build-tests && swift test --skip-build --parallel` runs everything against a simulated CLI and a real web engine. No account is used and no window opens.

The project uses the [MIT license](LICENSE). [AuditSuffixes.swift](https://github.com/Davie521/1PassAgent/blob/v0.1.16/Sources/PassAgentCore/AuditSuffixes.swift) includes the ICANN rules from the [Public Suffix List](https://publicsuffix.org/list/public_suffix_list.dat) and retains the [MPL 2.0](https://www.mozilla.org/MPL/2.0/) notice.

The purpose card and keychain helper derive in part from [op-why](https://github.com/Davie521/op-why) ([MIT](LICENSES/op-why.txt)). This is an independent project, not affiliated with 1Password, OpenAI or OpenCLI.
