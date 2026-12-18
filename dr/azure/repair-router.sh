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
command -v jq >/dev/null || dnf install -y jq
if command -v tailscale >/dev/null && systemctl is-active --quiet tailscaled; then
  state=$(tailscale status --json 2>/dev/null || true)
  jq -e '.BackendState=="NeedsLogin" or
      (.BackendState=="Running" and ((.Self.Tags // []) | index("tag:sol-aws-router") != null))' \
      <<< "$state" >/dev/null || { echo SOL_ROUTER_IDENTITY_UNEXPECTED; exit 1; }
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
REMOTE
  printf "echo '%s' | base64 -d > \"\$tmp/script\"\n" "$(base64 -w0 "$dir/configure-tailscale.sh")"
  printf "echo '%s' | base64 -d > \"\$tmp/unit\"\n" "$(base64 -w0 "$dir/sol-aws-tailscale.service")"
  cat <<'REMOTE'
bash -n "$tmp/script"
install -m 700 "$tmp/script" /usr/local/sbin/sol-aws-configure-tailscale
install -m 644 "$tmp/unit" /etc/systemd/system/sol-aws-tailscale.service
# RemainAfterExit on the original oneshot masks later logouts. Recheck periodically.
install -d /etc/systemd/system/sol-aws-tailscale.service.d
cat >/etc/systemd/system/sol-aws-tailscale.service.d/periodic.conf <<'UNIT'
[Service]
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
systemctl enable --now sol-aws-tailscale.timer
if ! systemctl restart sol-aws-tailscale.service; then
  journalctl -u sol-aws-tailscale.service -n 25 --no-pager -o cat |
    grep -E '^ERROR: (cannot read AWS router|SecretString must|Tailscale authentication|expected a running|existing IP rule)' || true
  exit 1
fi
tailscale status --json | jq -e '.BackendState=="Running" and .Self.Online and
  (.Self.Tags|index("tag:sol-aws-router") != null)' >/dev/null
[[ $(sysctl -n net.ipv4.ip_forward) == 1 ]]
systemctl is-active --quiet sol-aws-tailscale.timer
echo SOL_ROUTER_OK
REMOTE
} > "$tmp/run"
bash -n "$tmp/run"
jq -n --rawfile s "$tmp/run" '{commands:[$s],executionTimeout:["900"]}' > "$tmp/params"
cmd=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript \
  --parameters "file://$tmp/params" --query Command.CommandId --output text)
for _ in {1..190}; do
  sleep 5
  if ! aws ssm get-command-invocation --instance-id "$id" --command-id "$cmd" \
      --output json > "$tmp/result" 2>"$tmp/error"; then
    if grep -q InvocationDoesNotExist "$tmp/error"; then continue; fi
    echo "SSM status unavailable for $cmd" >&2; exit 1
  fi
  case $(jq -r .Status "$tmp/result") in
    Pending|InProgress|Delayed) continue ;;
    Success) jq -er .StandardOutputContent "$tmp/result" | grep -x SOL_ROUTER_OK; exit 0 ;;
    *) jq -r .StandardOutputContent "$tmp/result" | grep -E '^ERROR: |^SOL_ROUTER_' || true
       echo "Inspect SSM command $cmd and sol-aws-tailscale.service journal." >&2; exit 1 ;;
  esac
done
echo "Timeout waiting for $cmd" >&2
exit 1
