#!/usr/bin/env bash
# Runs as root on the current EC2 only, before the normal subnet routing unit.
set -euo pipefail
umask 077
export AWS_PAGER=""
tag=tag:sol-aws-router
fail() { echo "SOL_ROUTER_$1"; exit 1; }

# First installation (if cloud-init did not install the package) belongs to the
# existing EC2 bootstrap. Subsequent runs always check identity before login.
command -v tailscale >/dev/null || exit 0
systemctl enable --now tailscaled >/dev/null 2>&1 || fail DAEMON_FAILED
for _ in {1..15}; do
  state=$(tailscale status --json 2>/dev/null || true)
  backend=$(jq -r '.BackendState // "Unknown"' <<< "$state" 2>/dev/null || true)
  case "$backend" in
    Running|Stopped|NeedsLogin) break ;;
    NeedsMachineAuth) fail DEVICE_APPROVAL_REQUIRED ;;
    *) sleep 2 ;;
  esac
done
tagged() {
  jq -e --arg t "$tag" '(.Self.Tags // []) | index($t) != null' <<< "$state" >/dev/null
}
case "$backend" in
  Running|Stopped)
    tagged || fail IDENTITY_UNEXPECTED
    if [[ "$backend" == Stopped ]]; then
      tailscale up --timeout=30s >/dev/null 2>&1 || fail RESUME_FAILED
    fi
    exit 0 ;;
  NeedsLogin)
    jq -e '(.Self.Tags // []) | length == 0' <<< "$state" >/dev/null ||
      tagged || fail IDENTITY_UNEXPECTED ;;
  *) fail DAEMON_NOT_READY ;;
esac

# Never transmit key material through SSM, process arguments or the journal.
dir=$(mktemp -d "${TMPDIR:-/run}/sol-router.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
command -v aws >/dev/null || fail AWS_CLI_MISSING
if ! aws secretsmanager get-secret-value --region ap-northeast-2 \
    --secret-id soldesk/tailscale/aws-router-auth-key --query SecretString \
    --output text >"$dir/raw" 2>"$dir/aws-error"; then
  case "$(<"$dir/aws-error")" in
    *ResourceNotFoundException*) fail SECRET_MISSING ;;
    *DecryptionFailure*|*kms:Decrypt*) fail SECRET_KMS_DENIED ;;
    *AccessDenied*|*Unauthorized*) fail SECRET_ACCESS_DENIED ;;
    *"Unable to locate credentials"*|*InvalidClientTokenId*) fail INSTANCE_CREDENTIALS ;;
    *"endpoint URL"*|*"timed out"*) fail SECRET_ENDPOINT_UNREACHABLE ;;
    *) fail SECRET_READ_FAILED ;;
  esac
fi
# Accept raw plaintext or a single unambiguous field in console JSON.
jq -eRsj '
  def trim: gsub("^[[:space:]]+|[[:space:]]+$"; "");
  trim | if startswith("{") then
    fromjson | [.auth_key, .authKey, .authkey, .TS_AUTHKEY, .TS_AUTH_KEY] |
    map(select(. != null)) | select(length == 1) | .[0]
  else . end | strings | trim | select(test("^tskey-auth-[a-zA-Z0-9_-]+$"))
' "$dir/raw" >"$dir/key" 2>/dev/null || fail SECRET_FORMAT
if ! tailscale up --auth-key="file:$dir/key" --advertise-tags="$tag" \
    --advertise-routes=10.10.21.0/24,10.10.22.0/24 --accept-routes=true \
    --accept-dns=false --snat-subnet-routes=true --timeout=90s \
    >"$dir/login" 2>&1; then
  if tailscale status --json 2>/dev/null | jq -e '.BackendState=="NeedsMachineAuth"' >/dev/null; then
    fail DEVICE_APPROVAL_REQUIRED
  fi
  if grep -Eqi 'invalid key|invalid auth|expired|already used|revoked' "$dir/login"; then
    fail KEY_REJECTED
  fi
  if grep -Eqi 'invalid tag|tags? .*not (allowed|permitted|valid)' "$dir/login"; then
    fail TAG_DENIED
  fi
  fail LOGIN_FAILED
fi
state=$(tailscale status --json 2>/dev/null) || fail DAEMON_NOT_READY
jq -e '.BackendState=="Running"' <<< "$state" >/dev/null || fail LOGIN_INCOMPLETE
tagged || fail IDENTITY_UNEXPECTED
echo SOL_ROUTER_ENROLLED
