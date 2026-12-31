#!/usr/bin/env bash
unset BASH_ENV
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
if (( EUID == 0 )); then
    echo '請在隔離環境以普通帳戶執行' >&2
    exit 3
fi
if [[ -f SHA256SUMS ]]; then
    sha256sum -c SHA256SUMS
fi
python3 -V
/usr/bin/python3 -V
bash -n vps-node-ops.sh
if command -v shellcheck >/dev/null; then
    shellcheck -S warning vps-node-ops.sh tests/verify.sh
else
    echo 'SKIP ShellCheck unavailable'
fi
python3 -IB tests/test_ops.py
python3 -IB tests/check_local.py
if command -v systemd-analyze >/dev/null; then
    temp=$(mktemp -d)
    trap 'rm -rf -- "$temp"' EXIT
    mkdir -p "$temp/.local/bin"
    install -m 0755 vps-node-ops.sh "$temp/.local/bin/ops"
    mkdir -m 0700 "$temp/run"
    XDG_RUNTIME_DIR="$temp/run" HOME="$temp" systemd-analyze --user verify optional/vps-ops-sample.{service,timer}
    echo 'PASS user unit syntax only'
else
    echo 'SKIP systemd-analyze unavailable'
fi
if [[ $# == 1 && $1 == --loopback ]]; then
    python3 -IB tests/loopback.py
fi
echo 'Local checks completed. Review SKIP, partial results and remaining host gates.'
