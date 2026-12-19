#!/usr/bin/env bash
set -euo pipefail
umask 077
export AWS_PAGER=""

TAG=tag:sol-aws-router
ROUTES=10.10.21.0/24,10.10.22.0/24
SECRET_ID=soldesk/tailscale/aws-router-auth-key

# Serialise manual and systemd runs.
exec 9>/run/sol-aws-tailscale.lock
flock -w 30 9

if ! command -v tailscale >/dev/null 2>&1; then
  repo=$(mktemp /run/sol-tailscale-repo.XXXXXX)
  curl -fsSL --retry 4 --connect-timeout 10 --max-time 90 \
    https://pkgs.tailscale.com/stable/amazon-linux/2023/tailscale.repo -o "$repo"
  install -m 0644 "$repo" /etc/yum.repos.d/tailscale.repo
  rm -f "$repo"
  dnf install -y tailscale
fi

cat > /etc/sysctl.d/99-sol-aws-tailscale.conf <<'SYSCTL'
net.ipv4.ip_forward = 1
SYSCTL
sysctl -p /etc/sysctl.d/99-sol-aws-tailscale.conf

# Keep traffic to our own advertised DB networks on the VPC route even
# when another (older) router advertises the same prefixes in the tailnet.
ensure_local_rule() {
  local priority=$1 cidr=$2 existing
  existing=$(ip -4 rule show | awk -v p="$priority:" '$1 == p')
  if [[ -z "$existing" ]]; then
    ip -4 rule add priority "$priority" to "$cidr" lookup main
  elif [[ $(printf '%s\n' "$existing" | wc -l) != 1 ]] || \
       ! grep -Eq "^[[:space:]]*$priority:[[:space:]]+from all to ${cidr//./\\.} lookup main[[:space:]]*$" <<< "$existing"; then
    echo "ERROR: existing IP rule at priority $priority; inspect before retrying." >&2
    return 1
  fi
}
ensure_local_rule 2480 10.10.21.0/24
ensure_local_rule 2481 10.10.22.0/24

systemctl enable --now tailscaled
status=$(tailscale status --json 2>/dev/null || true)
state=$(jq -r '.BackendState // "Unknown"' <<< "$status" 2>/dev/null || true)
if [[ "$state" != Running ]]; then
  # Read the secret only on this instance, using its IAM role and IMDSv2.
  token=$(curl -fsS --connect-timeout 2 --max-time 5 -X PUT \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' \
    http://169.254.169.254/latest/api/token)
  region=$(curl -fsS --connect-timeout 2 --max-time 5 \
    -H "X-aws-ec2-metadata-token: $token" \
    http://169.254.169.254/latest/meta-data/placement/region)
  unset token
  keyfile=$(mktemp /run/sol-aws-tailscale-key.XXXXXX)
  trap 'rm -f "$keyfile"' EXIT
  if ! aws secretsmanager get-secret-value --region "$region" \
      --secret-id "$SECRET_ID" --query SecretString --output text > "$keyfile"; then
    echo "ERROR: cannot read AWS router auth key; check secret and instance role." >&2
    exit 1
  fi
  if ! grep -Eq '^tskey-auth-[^[:space:]]+$' "$keyfile"; then
    echo "ERROR: SecretString must be a raw Tailscale auth key." >&2
    exit 1
  fi
  # Avoid exposing the key or interactive authentication URL to logs.
  if ! tailscale up --auth-key="file:$keyfile" --advertise-tags="$TAG" \
      --advertise-routes="$ROUTES" --accept-routes=true \
      --accept-dns=false --snat-subnet-routes=true --timeout=90s >/dev/null 2>&1; then
    echo "ERROR: Tailscale authentication failed; verify expiry, tag and tailnet policy." >&2
    exit 1
  fi
  rm -f "$keyfile"
  trap - EXIT
fi

# Do not repurpose an already authenticated device with an unexpected identity.
if ! tailscale status --json | jq -e --arg tag "$TAG" \
    '.BackendState == "Running" and ((.Self.Tags // []) | index($tag) != null)' >/dev/null; then
  echo "ERROR: expected a running device with $TAG; inspect tailnet identity." >&2
  exit 1
fi

# Safe to repeat after reboot without consuming another auth key.
tailscale set --advertise-routes="$ROUTES" --accept-routes=true \
  --accept-dns=false --snat-subnet-routes=true

echo 'SOL AWS Tailscale router configured (route approval and DB reachability must be checked separately).'
