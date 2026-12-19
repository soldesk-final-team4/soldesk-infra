#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ "$EUID" -eq 0 ]] || { echo 'Root required'; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")"
vault="${1:?Key Vault name}"
identity="${2:?Managed identity client ID}"
routes="${3:?Azure advertised routes}"
tag="${4:?Expected tailnet tag}"
rds_ip="${5:?Live RDS private IPv4}"

if ! command -v tailscale >/dev/null 2>&1; then
  installer=$(mktemp)
  trap 'rm -f "$installer"' EXIT
  curl -fsSL --retry 3 https://tailscale.com/install.sh -o "$installer"
  bash "$installer"
fi

# Preserve forwarding across daily VM recreation and reboot.
printf '%s\n' 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-sol-dr-tailscale.conf
chmod 644 /etc/sysctl.d/99-sol-dr-tailscale.conf
sysctl -p /etc/sysctl.d/99-sol-dr-tailscale.conf
# Restore the local Azure DB rule on every deployment and at every boot.
# Install before accepting remote routes; do not restart tailscaled or re-enroll
# an existing authenticated device just to change local routing.
install -m 0755 configure-local-routing.sh /usr/local/sbin/sol-azure-local-routing
install -m 0644 sol-azure-local-routing.service /etc/systemd/system/sol-azure-local-routing.service
systemctl daemon-reload
systemctl enable sol-azure-local-routing.service
systemctl restart sol-azure-local-routing.service
systemctl enable --now tailscaled

python3 configure-tailscale.py "$vault" "$identity" "$routes" "$tag"
# Verify again after Tailscale has applied its accepted subnet routes.
/usr/local/sbin/sol-azure-local-routing verify
# Wait only for route/TCP convergence; do not repeat enrollment or modify any
# resources during retries. The controller still runs the stricter check-network.
python3 wait-rds-path.py "$rds_ip"
