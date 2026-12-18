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
python3 - "$rds_ip" <<'PY'
import ipaddress, sys
ip = ipaddress.IPv4Address(sys.argv[1])
if not any(ip in ipaddress.IPv4Network(cidr) for cidr in ("10.10.21.0/24", "10.10.22.0/24")):
    sys.exit("Invalid SOL RDS private IPv4")
PY

# Ensure the AWS peer is online, advertises the right private subnet, and the
# Azure VM can reach RDS over the Tailscale path. This is NOT proof of MySQL replication.
for i in $(seq 1 12); do
  if ip -4 route get "$rds_ip" | grep -Eq 'dev tailscale0([[:space:]]|$)' &&
     timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/3306"' _ "$rds_ip" 2>/dev/null; then
    echo 'SOL_DR_TAILSCALE_RDS_TCP_SUCCESS'
    exit 0
  fi
  (( i == 12 )) || sleep 5
done
echo 'SOL_DR_TAILSCALE_RDS_TCP_FAILED: verify AWS peer, route approval, ACL, RDS SG and MySQL port' >&2
exit 1
