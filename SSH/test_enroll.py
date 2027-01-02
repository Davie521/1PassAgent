"""Local shell, public metadata and simulated authorized_keys checks only."""

import json
import os
import resource
import runpy
import subprocess
import tempfile
from pathlib import Path

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
os.umask(0o077)
root = Path(__file__).resolve().parents[1]
tool = root / ".build/ssh/debug/1passagent"
d = runpy.run_path(str(root / "scripts/enroll_status.py"))
d["local_check"]()


def pub():
    return (
        Ed25519PrivateKey.generate()
        .public_key()
        .public_bytes(serialization.Encoding.OpenSSH, serialization.PublicFormat.OpenSSH)
        .decode()
        .split()[1]
    )


def check(condition):
    if not condition:
        raise SystemExit("本地登记验证未通过。")


def rejected(call):
    try:
        call()
    except SystemExit:
        return
    raise AssertionError("应拒绝")


def case(existing):
    home = Path(tempfile.mkdtemp(dir=root / ".build/ssh", prefix="enroll-check-"))
    ssh = home / ".ssh"
    ssh.mkdir(0o700)
    target = dict(
        alias="fixture",
        user=subprocess.check_output(["/usr/bin/id", "-un"]).decode().strip(),
        client=pub(),
        server=pub(),
        address="127.0.0.1",
        port=22,
    )
    f = ssh / "authorized_keys"
    before = b"# original public fixture"
    if existing:
        f.write_bytes(before)

    def session(script):
        r = subprocess.run(
            ["/bin/sh", "-s"],
            input=script.encode(),
            capture_output=True,
            timeout=6,
            env={"HOME": str(home), "PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh"},
        )
        if r.returncode:
            raise SystemExit("模拟远端退出 " + str(r.returncode))
        return r.stdout

    known = d["verify_ready"](target, session)
    if existing:
        f.write_bytes(before + b" changed")
        rejected(lambda: d["add"](target, known, session))
        check(f.read_bytes() == before + b" changed")
        known = d["verify_ready"](target, session)
    d["add"](target, known, session)
    data = f.read_bytes()
    if existing:
        check(data.startswith(before + b" changed\n"))
    check(data.count(b"restrict,command=") == 1)
    rejected(lambda: d["verify_ready"](target, session))
    check(f.read_bytes() == data)
    result = subprocess.run(["/usr/bin/ssh-keygen", "-lf", str(f)], capture_output=True)
    check(result.returncode == 0 and b"ED25519" in result.stdout)
    meta = home / ".1passagent"
    prof = meta / "ssh"
    prof.mkdir(0o700, parents=True)
    cfg = {
        "allowed_vaults": ["AI"],
        "vault_ids": {"AI": "a" * 26},
        "service_accounts": [{"name": "fixture", "vaults": ["a" * 26]}],
    }
    (meta / "config.json").write_text(json.dumps(cfg))
    p = prof / "fixture.json"
    p.write_text(
        json.dumps(
            dict(
                target=target,
                vault="AI",
                vaultID="a" * 26,
                service="fixture",
                item="b" * 26,
                operation="status",
            )
        )
    )
    result = subprocess.run(
        [tool, "ssh", "fixture", "status", "--check", "--json"],
        env={"HOME": str(home), "PATH": "/usr/bin:/bin"},
        capture_output=True,
    )
    check(
        result.returncode == 0 and json.loads(result.stdout) == {"checked": True, "online": False}
    )
    print("模拟远端登记、回读、重复拒绝、调试版离线核对通过。")


case(False)
case(True)
