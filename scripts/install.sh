#!/bin/sh
# 安装到用户目录，不需要 sudo。每个版本单独存放，切换时只改一个链接，因此可以随时回退。
# 不修改 op-why、fnox-why、opencli-fill、全局指令或 1Password 设置，也不读取任何条目。
set -eu
# 变量后面紧跟中文时要写成 ${名称}。否则在中文环境里，系统的 sh 会把中文的首字节当成变量名。

usage() {
    cat <<'EOF'
用法  scripts/install.sh [选项]
  （无选项）            安装或升级
  --rollback            换回上一个版本
  --uninstall           卸载程序和技能，保留配置、钥匙串组件和令牌
  --from 目录           使用这个目录里已编译好的程序
  --no-skill            不安装 Codex 技能
  --force               覆盖改动过的同版本文件，旧文件会先备份
  --replace-keychain    更换钥匙串组件，先确认服务账户令牌可恢复
环境变量  PREFIX（默认 ~/.local）、SKILLS_DIR（默认 ~/.agents/skills，Codex 从这里读取技能）
EOF
}

say() { printf '%s\n' "$*"; }
die() { printf '安装程序：%s\n' "$*" >&2; exit 1; }

action=install from='' skill=yes force=no keychain=no
while [ $# -gt 0 ]; do
    case $1 in
        --rollback) action=rollback ;;
        --uninstall) action=uninstall ;;
        --from) [ $# -gt 1 ] || die '--from 缺少目录。'; from=$2; shift ;;
        --no-skill) skill=no ;;
        --force) force=yes ;;
        --replace-keychain) keychain=yes ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 64 ;;
    esac
    shift
done

source_root=$(cd "$(dirname "$0")/.." && pwd)
prefix=${PREFIX:-$HOME/.local}
root=$prefix/share/1passagent
link=$prefix/bin/1passagent
skill_target=${SKILLS_DIR:-$HOME/.agents/skills}/1passagent

# 只动自己安装的东西。
check_link() {
    if [ -e "$link" ] || [ -L "$link" ]; then
        [ -L "$link" ] && [ "$(readlink "$link")" = "$root/current/1passagent" ] ||
            die "$link 已存在，而且不是本项目安装的，没有改动。"
    fi
}

check_skill() {
    [ "$skill" = yes ] || return 0
    [ -e "$skill_target" ] || [ -L "$skill_target" ] || return 0
    if [ -e "$root/current/skill" ] && diff -rq "$root/current/skill" "$skill_target" >/dev/null 2>&1; then return 0; fi
    [ "$force" = yes ] && [ -f "$skill_target/SKILL.md" ] ||
        die "$skill_target 已存在，内容和已安装的版本不同，没有改动。确认后可以加 --force，旧文件会先备份。"
    backup=$root/backups/skill-$(date +%Y%m%d%H%M%S)
    mkdir -p "$root/backups"
    cp -R "$skill_target" "$backup"
    say "已备份原来的技能：$backup"
}

switch_to() {
    rm -f "$root/current.new" # 上次安装中断时可能留下
    ln -s "$root/versions/$1" "$root/current.new"
    mv -fh "$root/current.new" "$root/current"
    if [ "$skill" = yes ] && [ -d "$root/current/skill" ]; then
        mkdir -p "$(dirname "$skill_target")"
        rm -rf "$skill_target.new"
        cp -R "$root/current/skill" "$skill_target.new"
        rm -rf "$skill_target"
        mv "$skill_target.new" "$skill_target"
    fi
}

current_version() { [ -L "$root/current" ] && basename "$(readlink "$root/current")" || true; }

case $action in
install)
    if [ -z "$from" ]; then
        if [ -x "$source_root/bin/1passagent" ]; then
            from=$source_root/bin
        else
            say '正在编译…'
            swift build -c release --package-path "$source_root" --product 1passagent
            swift build -c release --package-path "$source_root" --product 1passagent-card
            swift build -c release --package-path "$source_root" --product 1passagent-keychain
            from=$(swift build -c release --package-path "$source_root" --show-bin-path)
        fi
    fi
    for name in 1passagent 1passagent-card 1passagent-keychain; do
        [ -x "$from/$name" ] || die "$from 里没有 ${name}。"
    done
    version=$("$from/1passagent" --version | awk '{print $2}')
    case $version in [0-9]*[!0-9A-Za-z.-]* | '' | [!0-9]*) die '无法识别版本号。' ;; esac
    case "$version" in
        *-ssh.*) [ -x "$from/1passagent-ssh" ] || die '缺少配套的只读 SSH 客户端。' ;;
    esac
    check_link
    check_skill

    umask 077
    mkdir -p "$root/versions" "$root/keychain" "$prefix/bin"
    draft=$root/versions/.$version.new
    rm -rf "$draft"
    mkdir "$draft"
    for name in 1passagent 1passagent-card 1passagent-keychain; do cp "$from/$name" "$draft/$name"; done
    case "$version" in
        *-ssh.*) cp "$from/1passagent-ssh" "$draft/1passagent-ssh" ;;
    esac
    chmod 755 "$draft"/1passagent*
    cp -R "$source_root/skill/1passagent" "$draft/skill"

    target=$root/versions/$version
    if [ -e "$target" ] && ! diff -rq "$target" "$draft" >/dev/null 2>&1; then
        if [ "$force" != yes ]; then
            rm -rf "$draft"
            die "$version 已安装，但内容不同，没有改动。确认后可以加 --force，旧文件会先备份。"
        fi
        mkdir -p "$root/backups"
        backup=$root/backups/$version-$(date +%Y%m%d%H%M%S)
        mv "$target" "$backup"
        say "已备份原来的程序：$backup"
    fi
    if [ -e "$target" ]; then rm -rf "$draft"; else mv "$draft" "$target"; fi

    # macOS 把钥匙串访问权限绑定到具体的程序文件，所以升级时默认不更换这个组件。
    if [ ! -e "$root/keychain/1passagent-keychain" ] || [ "$keychain" = yes ]; then
        cp "$target/1passagent-keychain" "$root/keychain/.new"
        mv -f "$root/keychain/.new" "$root/keychain/1passagent-keychain"
        [ "$keychain" = no ] || say '已更换钥匙串组件。旧令牌可能无法读取，请先核实恢复来源并单独授权，切勿自动删除。'
    fi

    before=$(current_version)
    switch_to "$version"
    if [ -n "$before" ] && [ "$before" != "$version" ]; then printf '%s\n' "$before" >"$root/previous"; fi
    [ -L "$link" ] || ln -s "$root/current/1passagent" "$link"
    say "已安装 1passagent ${version}：$link"
    [ "$skill" = no ] || say "Codex 技能：${skill_target}。在 Codex 里写 \$1passagent 点名使用。"
    case ":$PATH:" in *":$prefix/bin:"*) ;; *) say "请把 $prefix/bin 加入 PATH。" ;; esac
    say '现有的 op-why、fnox-why 和 opencli-fill 没有改动。运行 1passagent doctor 可以离线检查。'
    ;;
rollback)
    check_link
    check_skill
    [ -f "$root/previous" ] || die '没有可以回退的版本。'
    previous=$(cat "$root/previous")
    case $previous in [0-9]*[!0-9A-Za-z.-]* | '' | [!0-9]*) die '回退版本号无效。' ;; esac
    [ ! -L "$root/versions/$previous" ] || die '回退版本目录不能是链接。'
    [ -x "$root/versions/$previous/1passagent" ] || die "版本 $previous 的文件不完整，没有改动。"
    before=$(current_version)
    switch_to "$previous"
    printf '%s\n' "$before" >"$root/previous"
    say "已回退到 ${previous}。再次执行可以换回 ${before}。"
    ;;
uninstall)
    check_link
    if [ -d "$skill_target" ] && [ "$skill" = yes ]; then
        if diff -rq "$root/current/skill" "$skill_target" >/dev/null 2>&1; then rm -rf "$skill_target"
        else say "技能内容改动过，已保留：$skill_target"; fi
    fi
    rm -f "$link" "$root/current" "$root/previous"
    rm -rf "$root/versions"
    say '已卸载。以下内容保留，需要时请自行删除：'
    say "  $HOME/.1passagent（配置和任务记录）"
    say "  $root/keychain（钥匙串组件，删除令牌请先运行它的 --remove）"
    ;;
esac
