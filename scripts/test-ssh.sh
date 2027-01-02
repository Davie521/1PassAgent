#!/bin/bash
# Synthetic service account and a fresh local test server. No real vault or remote hosts.
set -euo pipefail
cd "$(dirname "$0")/.."
export GOWORK=off
./scripts/build-ssh.sh debug
bin="$(swift build --show-bin-path -c debug --scratch-path .build/ssh)"
# Keep fixture socket paths below macOS's sockaddr_un limit.
if [[ $(pwd -P | wc -c) -le 57 ]]; then
    lab="$(mktemp -d .build/c.XXXXXX)"
else
    lab="$(mktemp -d /tmp/1pa-ssh.XXXXXXXX)"
fi
lab="$(cd "$lab" && pwd -P)"
cp "$bin/1passagent" "$bin/1passagent-ssh" "$lab/"
(cd SSH && go vet -mod=readonly ./... && go mod verify)
(cd SSH/verify && go vet -mod=readonly ./... && go build -mod=readonly -o "$lab/fake-service" .)
"$lab/fake-service" --test
python3 -I SSH/test_enroll.py
