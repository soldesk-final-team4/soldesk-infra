#!/usr/bin/env bash
# VS Code Dev Container or GitHub Ubuntu runner. No system-wide installation.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
case "${1:-}" in
  check-network) exec python3 dr/azure/check_rds_path.py ;;
  repair-router|repair-network) exec bash "dr/azure/$1.sh" ;;
  verify|bootstrap-empty) ;;
  *) echo 'Usage: bash dr/azure/dr.sh check-network|repair-router|repair-network|bootstrap-empty|verify' >&2; exit 2 ;;
esac
tools=$(mktemp -d)
trap 'rm -rf "$tools"' EXIT
if ! command -v session-manager-plugin >/dev/null; then
  [[ $(uname -m) == x86_64 ]] || { echo "Install AWS Session Manager plugin first"; exit 1; }
  curl -fsSL --retry 3 --max-time 90 \
    https://s3.amazonaws.com/session-manager-downloads/plugin/1.2.936.0/ubuntu_64bit/session-manager-plugin.deb \
    -o "$tools/plugin.deb"
  echo "f042771a760edf8397c05bcd163179b60016ef2c374cab8df3d9da91e5da6200  $tools/plugin.deb" | sha256sum -c -
  dpkg-deb -x "$tools/plugin.deb" "$tools"
  export PATH="$tools/usr/local/sessionmanagerplugin/bin:$PATH"
fi
session-manager-plugin --version
python3 -m venv "$tools/env"
"$tools/env/bin/python" -m pip install --disable-pip-version-check -q PyMySQL==1.2.4
"$tools/env/bin/python" -B dr/azure/replicate.py "$1"
