#!/usr/bin/env bash
# Install the repository's existing bootstrap in place, including on older EC2 instances.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
export AWS_REGION=ap-northeast-2 AWS_PAGER="" AWS_ACCOUNT_ID=350353785437
[[ $(aws sts get-caller-identity --query Account --output text) == "$AWS_ACCOUNT_ID" ]]
id=$(aws ec2 describe-instances --filters Name=tag:Name,Values=SOL-bastion-EC2 \
  Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId' \
  --output json | jq -er 'if length == 1 then .[0] else error("Expected one bastion") end')
[[ $id =~ ^i-[a-f0-9]+$ ]]
echo "Target: $id"
dir=infra/aws/modules/ec2
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
  cat <<'REMOTE'
#!/bin/bash
set -euo pipefail
umask 077
if command -v cloud-init >/dev/null; then
  rc=0
  timeout 240 cloud-init status --wait >/dev/null 2>&1 || rc=$?
  if [[ $rc == 124 ]]; then echo SOL_ROUTER_CLOUD_INIT_TIMEOUT; exit 1; fi
fi
command -v jq >/dev/null || dnf install -y jq
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
REMOTE
  printf "echo '%s' | base64 -d > \"\$tmp/script\"\n" "$(base64 -w0 "$dir/configure-tailscale.sh")"
  printf "echo '%s' | base64 -d > \"\$tmp/unit\"\n" "$(base64 -w0 "$dir/sol-aws-tailscale.service")"
  printf "echo '%s' | base64 -d > \"\$tmp/enroll\"\n" "$(base64 -w0 "dr/azure/router-enroll.sh")"
  cat <<'REMOTE'
bash -n "$tmp/script"
bash -n "$tmp/enroll"
install -m 700 "$tmp/enroll" /usr/local/sbin/sol-aws-router-enroll
install -m 700 "$tmp/script" /usr/local/sbin/sol-aws-configure-tailscale
install -m 644 "$tmp/unit" /etc/systemd/system/sol-aws-tailscale.service
# RemainAfterExit on the original oneshot masks later logouts. Recheck periodically.
install -d /etc/systemd/system/sol-aws-tailscale.service.d
cat >/etc/systemd/system/sol-aws-tailscale.service.d/periodic.conf <<'UNIT'
[Service]
ExecStartPre=/usr/local/sbin/sol-aws-router-enroll
RemainAfterExit=no
Restart=no
UNIT
cat >/etc/systemd/system/sol-aws-tailscale.timer <<'UNIT'
[Unit]
Description=Recheck SOL AWS router enrollment
[Timer]
OnBootSec=90s
OnUnitInactiveSec=3min
Unit=sol-aws-tailscale.service
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable sol-aws-tailscale.service
started=$(date +%s)
if ! systemctl restart sol-aws-tailscale.service; then
  systemctl enable --now sol-aws-tailscale.timer
  journalctl -u sol-aws-tailscale.service --since "@$started" -n 60 --no-pager -o cat |
    grep -E '^SOL_ROUTER_[A-Z_]+$|^ERROR: (cannot read AWS router|SecretString must|Tailscale authentication|expected a running|existing IP rule)' || true
  exit 1
fi
systemctl enable --now sol-aws-tailscale.timer
for _ in {1..15}; do
  if tailscale status --json | jq -e '.BackendState=="Running" and .Self.Online and
      (.Self.Tags|index("tag:sol-aws-router") != null)' >/dev/null; then
    break
  fi
  sleep 2
done
tailscale status --json | jq -er 'select(.BackendState=="Running" and .Self.Online and
  (.Self.Tags|index("tag:sol-aws-router") != null)) |
  "SOL_ROUTER_NODE=" + .Self.ID + " IP=" + .Self.TailscaleIPs[0]' || {
  echo SOL_ROUTER_NOT_ONLINE; exit 1
}
tailscale debug prefs | jq -e '
  .NoSNAT==false and
  (.AdvertiseRoutes | index("10.10.21.0/24")!=null and index("10.10.22.0/24")!=null)' >/dev/null || {
  echo SOL_ROUTER_ADVERTISE_OR_SNAT_FAILED; exit 1
}
[[ $(sysctl -n net.ipv4.ip_forward) == 1 ]]
systemctl is-active --quiet sol-aws-tailscale.timer
echo SOL_ROUTER_OK
REMOTE
} > "$tmp/run"
bash -n "$tmp/run"
jq -n --rawfile s "$tmp/run" '{commands:[$s],executionTimeout:["900"]}' > "$tmp/params"
# Newly built instances may still be registering with SSM. Retry only a
# rejected target, never a command with unknown delivery status. This also
# avoids requiring account-wide ssm:DescribeInstanceInformation.
for attempt in {1..18}; do
  if cmd=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript \
      --parameters "file://$tmp/params" --query Command.CommandId --output text 2>"$tmp/send-error"); then
    break
  fi
  if ! grep -q '(InvalidInstanceId)' "$tmp/send-error" || [[ "$attempt" == 18 ]]; then
    cat "$tmp/send-error" >&2
    exit 1
  fi
  sleep 10
done
for _ in {1..190}; do
  sleep 5
  if ! aws ssm get-command-invocation --instance-id "$id" --command-id "$cmd" \
      --output json > "$tmp/result" 2>"$tmp/error"; then
    if grep -q InvocationDoesNotExist "$tmp/error"; then continue; fi
    echo "SSM status unavailable for $cmd" >&2; exit 1
  fi
  case $(jq -r .Status "$tmp/result") in
    Pending|InProgress|Delayed) continue ;;
    Success)
      jq -er .StandardOutputContent "$tmp/result" | grep -E '^SOL_ROUTER_NODE=[a-zA-Z0-9_-]+ IP=[0-9.]+$' || true
      jq -er .StandardOutputContent "$tmp/result" | grep -x SOL_ROUTER_OK
      exit 0 ;;
    *) jq -r .StandardOutputContent "$tmp/result" | grep -E '^ERROR: |^SOL_ROUTER_' || true
       echo "Inspect SSM command $cmd and sol-aws-tailscale.service journal." >&2; exit 1 ;;
  esac
done
echo "Timeout waiting for $cmd" >&2
exit 1
