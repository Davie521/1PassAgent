#!/bin/sh
# 生成发布包：Apple 芯片和 Intel 通用的程序、安装脚本、技能和说明，外加校验值。
# 用法  scripts/package.sh [输出目录]
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
output=${1:-$root/.build/dist}
mkdir -p "$output"
output=$(cd "$output" && pwd)

for name in 1passagent 1passagent-card 1passagent-keychain; do
    swift build -c release --arch arm64 --arch x86_64 --package-path "$root" --product "$name"
done
built=$(swift build -c release --arch arm64 --arch x86_64 --package-path "$root" --show-bin-path)
version=$("$built/1passagent" --version | awk '{print $2}')
package=1passagent-v$version-macos

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/$package/bin" "$stage/$package/scripts"
for name in 1passagent 1passagent-card 1passagent-keychain; do
    cp "$built/$name" "$stage/$package/bin/$name"
    # 本地签名，没有 Apple 公证。固定的标识让系统能认出同一个组件。
    codesign --force --sign - --identifier "io.github.davie521.$name" "$stage/$package/bin/$name"
done
cp "$root/scripts/install.sh" "$stage/$package/scripts/"
for item in skill docs LICENSE LICENSES README.md README.en.md SECURITY.md CHANGELOG.md; do cp -R "$root/$item" "$stage/$package/"; done

rm -f "$output/$package.zip"
(cd "$stage" && zip -qry -X "$output/$package.zip" "$package")
(cd "$output" && shasum -a 256 "$package.zip" | tee "$package.zip.sha256")
