"""One-time enrollment for a user-approved macOS endpoint. Run with Python -I."""

import argparse
import base64
import contextlib
import ipaddress
import json
import os
import re
import resource
import secrets
import shlex
import stat
import subprocess
import sys
import time
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

HOME = Path.home()
ROOT = HOME / ".1passagent"
CLI = HOME / ".local/bin/1passagent"
SSH = "/usr/bin/ssh"
ALIAS = re.compile(r"[a-z0-9][a-z0-9-]{0,38}")
ACCOUNT = re.compile(r"[a-z_][a-z0-9_-]{0,30}")


def require(ok, msg):
    if not ok:
        raise SystemExit(msg)


def run(args, data=None, timeout=30):
    try:
        r = subprocess.run(
            args, input=b"" if data is None else data, capture_output=True, timeout=timeout
        )
    except subprocess.TimeoutExpired:
        raise SystemExit("操作超时，状态未知。未重试。")
    if r.returncode:
        message = "操作未成功，已停止，退出码 " + str(r.returncode)
        if str(args[0]) == str(CLI):
            code = re.search(rb"\bS-[0-9a-f]{6,16}\b", r.stderr)
            if code:
                message += "，停止编号 " + code[0].decode()
        raise SystemExit(message)
    return r.stdout


def check_dir(path):
    st = path.lstat()
    require(
        st.st_uid == os.getuid() and stat.S_ISDIR(st.st_mode) and stat.S_IMODE(st.st_mode) == 0o700,
        "目录权限不符。",
    )


def put(path, data):
    with path.open("xb") as out:
        out.write(data)
        out.flush()
        os.fsync(out.fileno())


def configuration(vault, service):
    check_dir(ROOT)
    p = ROOT / "config.json"
    st = p.lstat()
    require(
        stat.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and not st.st_mode & 0o077,
        "配置文件权限不符。",
    )
    d = json.loads(p.read_bytes())
    uid = d["vault_ids"][vault]
    require(re.fullmatch("[a-z0-9]{26}", uid) and vault in {"AI", "Work"}, "无法核实普通库。")

    def resolve(k):
        return d["vault_ids"].get(k, k)

    require(
        uid in map(resolve, d["allowed_vaults"])
        and uid not in map(resolve, d.get("protected_vaults", [])),
        "该库不在免交互范围。",
    )
    matches = [s for s in d["service_accounts"] if uid in s["vaults"]]
    require(
        len(matches) == 1 and matches[0]["name"] == service and not matches[0].get("opWhyKeychain"),
        "服务账户不匹配。",
    )
    return uid


def endpoint(alias, user):
    require(ALIAS.fullmatch(alias) and ACCOUNT.fullmatch(user), "主机别名或用户格式错误。")
    lines = run([SSH, "-G", "-T", alias]).decode().splitlines()
    d = dict(line.split(" ", 1) for line in lines if " " in line)
    require(
        d["user"] == user
        and d["port"] == "22"
        and d.get("forwardagent") == "no"
        and d.get("identityagent") == str(HOME / ".1password/agent.sock")
        and not any(n in d for n in ["proxycommand", "proxyjump", "remotecommand", "localcommand"]),
        "现有 SSH 目标与批准范围不符。",
    )
    ip = ipaddress.IPv4Address(d["hostname"])
    require(not (ip.is_multicast or ip.is_unspecified or ip.is_loopback), "目标地址无效。")
    lookup = d.get("hostkeyalias", d["hostname"])
    require(
        re.fullmatch(r"[A-Za-z0-9_.-]+", lookup) and not lookup.startswith("-"),
        "主机信任别名无效。",
    )
    keys = (
        run(["/usr/bin/ssh-keygen", "-F", lookup, "-f", str(HOME / ".ssh/known_hosts")])
        .decode()
        .splitlines()
    )
    known = {r.split()[2] for r in keys if len(r.split()) >= 3 and r.split()[1] == "ssh-ed25519"}
    require(
        len(known) == 1 and not any(r.startswith("@") for r in keys), "无法核实唯一可信主机公钥。"
    )
    pin = known.pop()
    require(len(base64.b64decode(pin, validate=True)) == 51, "主机公钥格式不符。")
    return dict(alias=alias, address=str(ip), user=d["user"], port=22, server=pin)


# The remote shell sees a fixed string. SSH_ORIGINAL_COMMAND is only compared,
# never parsed as code. The only returned numbers are uptime and disk counts.
READ_STATUS = '''set -efu; set -- $(/usr/sbin/sysctl -n kern.boottime); boot=${4%,}; now=$(/bin/date +%s); set -- $(/bin/df -kP / | /usr/bin/tail -n 1); echo "1PA-STATUS-1 $(/usr/bin/uname -s) $((now - boot)) $2 $4"'''
GUARD = (
    """case "${SSH_ORIGINAL_COMMAND-}" in 1passagent-status-v1) exec /usr/bin/env -i LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin /bin/sh -c """
    + shlex.quote(READ_STATUS)
    + """ ;; *) exit 126 ;; esac"""
)


def auth_line(pub, alias):
    require(
        len(base64.b64decode(pub, validate=True)) == 51 and ALIAS.fullmatch(alias), "无效公钥。"
    )
    return (
        'restrict,command="'
        + GUARD.replace('"', r"\"")
        + '" ssh-ed25519 '
        + pub
        + " 1passagent-status-"
        + alias
    )


def preflight(t):
    return (
        """set -eu
test "$(/usr/bin/id -un)" = """
        + shlex.quote(t["user"])
        + """
test "$(/usr/bin/uname -s)" = Darwin
case "$SHELL" in /bin/sh|/bin/zsh|/bin/bash) ;; *) exit 81 ;; esac
cd "$HOME"
test -d .ssh && test ! -L .ssh
test "$(/usr/bin/stat -f '%u' .ssh)" = "$(/usr/bin/id -u)"
test "$(/usr/bin/stat -f '%Lp' .ssh)" = 700
f=.ssh/authorized_keys
test ! -L "$f"
if test -e "$f"; then
  test -f "$f" && test -w "$f"
  test "$(/usr/bin/stat -f '%u:%l' "$f")" = "$(/usr/bin/id -u):1"
  case "$(/usr/bin/stat -f '%Lp' "$f")" in 600|644) ;; *) exit 82 ;; esac
  if /usr/bin/grep -qF ' 1passagent-status-"""
        + t["alias"]
        + """' "$f"; then exit 83; fi
  before=$(/usr/bin/shasum -a 256 < "$f" | /usr/bin/awk '{print $1}')
else
  before=absent
fi
"""
    )


def verify_ready(t, session):
    src = (
        preflight(t)
        + """echo "READY $before"
/usr/bin/env -i LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin /bin/sh -c """
        + shlex.quote(READ_STATUS)
        + "\n"
    )
    lines = session(src).decode().splitlines()
    require(
        len(lines) == 2
        and re.fullmatch(r"READY (absent|[a-f0-9]{64})", lines[0])
        and re.fullmatch(r"1PA-STATUS-1 Darwin [0-9]+ [0-9]+ [0-9]+", lines[1]),
        "无法核实远端身份或状态。",
    )
    return lines[0].split()[1]


def add(t, before, session):
    line = auth_line(t["client"], t["alias"])
    script = (
        preflight(t)
        + """test "$before" = """
        + shlex.quote(before)
        + """
umask 077
line="""
        + shlex.quote(line)
        + """
if test "$before" = absent; then
  ( set -C; /usr/bin/printf '%s\\n' "$line" > "$f" )
else
  /usr/bin/printf '\\n%s\\n' "$line" >> "$f"
fi
test "$(/usr/bin/grep -Fxc "$line" "$f")" = 1
echo ADDED
"""
    )
    require(session(script) == b"ADDED\n", "远程写入结果不明确，禁止重试。")
    verify = (
        """set -eu
test "$(/usr/bin/id -un)" = """
        + shlex.quote(t["user"])
        + """
line="""
        + shlex.quote(line)
        + """
test "$(/usr/bin/grep -Fxc "$line" "$HOME/.ssh/authorized_keys")" = 1
echo VERIFIED
"""
    )
    require(session(verify) == b"VERIFIED\n", "远程回读未通过，未重试。")


@contextlib.contextmanager
def session_for(t):
    # Pin the user, literal IP and exact known Ed25519 host key. No new host trust.
    address = t["address"]
    folder = ROOT / "ssh"
    sock = str(folder / ("setup-" + secrets.token_hex(6)))
    pkey = folder / (t["alias"] + ".known")
    row = (address + " ssh-ed25519 " + t["server"] + "\n").encode()
    if not pkey.exists():
        put(pkey, row)
    require(not pkey.is_symlink() and pkey.read_bytes() == row, "服务器公钥与登记记录不符。")
    old = [SSH, "-G", "-T", t["alias"]]
    parsed = [
        line.split(" ", 1)
        for line in run(old).decode().splitlines()
        if line.startswith("identityfile ")
    ]
    opts = [
        "-F",
        "/dev/null",
        "-S",
        sock,
        "-l",
        t["user"],
        "-p",
        "22",
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=yes",
        "-o",
        "UserKnownHostsFile=" + str(pkey),
        "-o",
        "GlobalKnownHostsFile=/dev/null",
        "-o",
        "UpdateHostKeys=no",
        "-o",
        "HostKeyAlgorithms=ssh-ed25519",
        "-o",
        "ConnectTimeout=12",
        "-o",
        "ForwardAgent=no",
        "-o",
        "ClearAllForwardings=yes",
    ]
    identity = ["-o", "IdentityAgent=" + str(HOME / ".1password/agent.sock")]
    if any(x[1].endswith(".pub") for x in parsed):
        require(len(parsed) == 1 and parsed[0][1].endswith(".pub"), "未找到核实的原登录公钥。")
        identity += ["-o", "IdentitiesOnly=yes", "-i", os.path.expanduser(parsed[0][1])]
    else:
        require(
            not any(Path(os.path.expanduser(x[1])).is_file() for x in parsed),
            "只支持已核实的 1Password 代理身份。",
        )
        identity += ["-o", "IdentityFile=none"]
    master = subprocess.Popen(
        [SSH, *opts, *identity, "-M", "-N", "-T", address],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        until = time.monotonic() + 150
        while not os.path.exists(sock):
            require(
                master.poll() is None and time.monotonic() < until,
                "原有 SSH 身份未建立连接，未继续。",
            )
            time.sleep(0.4)
        run([SSH, *opts, "-O", "check", address])

        def session(script):
            require(master.poll() is None, "原始连接已结束。")
            return run(
                [
                    SSH,
                    *opts,
                    "-o",
                    "IdentityAgent=none",
                    "-o",
                    "ProxyCommand=/usr/bin/false",
                    "-T",
                    address,
                    "/bin/sh -s",
                ],
                script.encode(),
            )

        yield session
    finally:
        if master.poll() is None:
            master.terminate()
            try:
                master.wait(3)
            except subprocess.TimeoutExpired:
                master.kill()
                master.wait()


def create(t, vault, uid, service):
    reason = "为已核实的远端 Mac 新建只读状态检查密钥，隔离日常登录"
    task = json.loads(
        run(
            [
                CLI,
                "task",
                "begin",
                "--write",
                "--minutes",
                "8",
                "--vault",
                vault,
                "--reason",
                reason,
                "--json",
            ]
        )
    )["task"]
    require(re.fullmatch(r"[a-f0-9]{20}", task), "任务编号未知。")
    try:
        key = Ed25519PrivateKey.generate()
        t["client"] = (
            key.public_key()
            .public_bytes(serialization.Encoding.OpenSSH, serialization.PublicFormat.OpenSSH)
            .decode()
            .split()[1]
        )
        value = key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.OpenSSH,
            serialization.NoEncryption(),
        )
        del key
        require(configuration(vault, service) == uid, "配置变化。")
        try:
            receipt = json.loads(
                run(
                    [
                        CLI,
                        "create",
                        "api",
                        "--vault",
                        vault,
                        "--title",
                        "1PassAgent SSH status - " + t["alias"],
                        "--username",
                        t["user"],
                        "--hostname",
                        t["alias"],
                        "--task",
                        task,
                        "--secret-stdin",
                        "--json",
                    ],
                    value,
                    timeout=320,
                )
            )
        finally:
            del value
        require(re.fullmatch("[a-z0-9]{26}", receipt["item"]), "条目写入结果不明确，不可重试。")
        return receipt["item"]
    finally:
        run([CLI, "task", "end", "--task", task])


def enroll(alias, user, vault, service):
    require(
        os.getuid() != 0
        and "ONEPASSAGENT_TASK" not in os.environ
        and "ONEPASSAGENT_UNATTENDED" not in os.environ,
        "只能在本人独立会话登记。",
    )
    require(run([CLI, "--version"]).strip() == b"1passagent 0.1.18-ssh.1-local", "需要已核实版本。")
    uid = configuration(vault, service)
    t = endpoint(alias, user)
    folder = ROOT / "ssh"
    folder.mkdir(mode=0o700, exist_ok=True)
    check_dir(folder)
    path = folder / (alias + ".json")
    draft = folder / (alias + ".pending")
    require(
        not any(os.path.lexists(p) for p in (path, draft)), "已存在登记或未完成的写入，请先核查。"
    )
    result = json.loads(
        run(
            [
                CLI,
                "vault-info",
                "--vault",
                uid,
                "--unattended",
                "--reason",
                "核实只读状态密钥将保存的普通库",
                "--json",
            ],
            timeout=55,
        )
    )
    require(result.get("names") == [vault], "库名不符，已停止。")
    print("普通库绑定通过，开始核实原有 SSH 登录与远端身份。", flush=True)
    with session_for(t) as session:
        before = verify_ready(t, session)
        print("远程只读检查通过，开始创建独立的状态检查凭据。", flush=True)
        item = create(t, vault, uid, service)
        profile = dict(
            target=t, vault=vault, vaultID=uid, service=service, item=item, operation="status"
        )
        put(draft, json.dumps(profile, separators=(",", ":")).encode())
        require(
            configuration(vault, service) == uid
            and endpoint(alias, user) == {k: v for k, v in t.items() if k != "client"},
            "登记信息变化，未写入远端。",
        )
        require(verify_ready(t, session) == before, "授权文件变化，未写入远端。")
        add(t, before, session)
        require(not os.path.lexists(path), "本地登记冲突。")
        draft.rename(path)
        print("受限公钥已追加并回读。", flush=True)
    run([CLI, "ssh", alias, "status", "--check"])
    result = json.loads(
        run(
            [
                CLI,
                "ssh",
                alias,
                "status",
                "--unattended",
                "--reason",
                "验证专用密钥独立完成主机状态检查",
                "--json",
            ],
            timeout=80,
        )
    )
    require(
        result.get("host") == alias
        and 0 < result["freeKiB"] <= result["totalKiB"]
        and result["uptimeSeconds"] >= 0,
        "实机验证未通过。",
    )
    print("原始连接已关闭，专用密钥新建连接及状态检查成功。")


def local_check():
    # No network, vault calls, key generation or writes.
    for shell in ["/bin/sh", "/bin/zsh", "/bin/bash"]:
        for op in ["1passagent-status-v1", "", "other", "1passagent-status-v1 extra"]:
            env = {"PATH": "/usr/bin:/bin", "SSH_ORIGINAL_COMMAND": op}
            args = [shell] + (["-f"] if shell == "/bin/zsh" else []) + ["-c", GUARD]
            r = subprocess.run(
                args, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=8
            )
            if op == "1passagent-status-v1":
                require(
                    r.returncode == 0
                    and re.fullmatch(rb"1PA-STATUS-1 Darwin [0-9]+ [0-9]+ [0-9]+\n", r.stdout),
                    "状态回执异常。",
                )
            else:
                require(r.returncode == 126 and not r.stdout, "超范围命令未被拒绝。")
    print("三种登录 shell 的固定命令与拒绝测试通过。")


if __name__ == "__main__":
    require(sys.flags.isolated, "请使用 python3 -I 运行登记程序。")
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    arg = argparse.ArgumentParser(
        allow_abbrev=False, description="登记一台已得到明确授权的只读状态检查主机"
    )
    arg.add_argument("--alias")
    arg.add_argument("--expected-user")
    arg.add_argument("--service")
    arg.add_argument("--vault", choices=["AI", "Work"])
    arg.add_argument("--write-status-only", action="store_true")
    arg.add_argument("--self-test", action="store_true")
    args = arg.parse_args()
    try:
        if args.self_test and not args.write_status_only:
            local_check()
        elif (
            args.write_status_only
            and args.alias
            and args.expected_user
            and args.service
            and args.vault
            and not args.self_test
        ):
            enroll(args.alias, args.expected_user, args.vault, args.service)
        else:
            arg.error("需要明确目标、普通库和只读状态登记授权。")
    except (OSError, ValueError, KeyError, IndexError, TypeError, subprocess.SubprocessError):
        raise SystemExit("遇到异常，已停止。请核查本地、远端和保险库状态，禁止自动重试。")
