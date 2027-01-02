#!/bin/bash
# Opt-in native build. Pin the exact client binary used for this build.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-release}
case "$mode" in debug|release) ;; *) echo 'Expected debug or release' >&2; exit 64;; esac
export GOWORK=off
bin="$(swift build --show-bin-path -c "$mode" --scratch-path .build/ssh)"
mkdir -p "$bin"
(cd SSH && CGO_ENABLED=0 go build -trimpath -mod=readonly -ldflags '-s -w' -o "$bin/1passagent-ssh" .)
digest="$(shasum -a 256 "$bin/1passagent-ssh" | cut -d ' ' -f1)"
[[ "$digest" =~ ^[a-f0-9]{64}$ ]]
printf 'enum SSHBuild { static let digest = "%s" }\n' "$digest" > Sources/PassAgentCore/SSHBuild.swift
for product in 1passagent 1passagent-card 1passagent-keychain; do
    swift build -c "$mode" -j 4 --scratch-path .build/ssh -Xswiftc -DONEPASSAGENT_SSH --product "$product"
done
printf 'Built %s\n' "$bin"
