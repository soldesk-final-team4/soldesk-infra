#!/usr/bin/env bash
# Prefer the Azure VNet for our DB subnet, not a stale Tailscale subnet router.
set -euo pipefail

priority=2490
cidr=10.20.21.0/24
# Route lookup only; this address need not be assigned to a live DB server.
probe_ip=10.20.21.4
mode=${1:-apply}

fail() {
  echo "SOL_DR_LOCAL_ROUTING_FAILED: $*" >&2
  exit 1
}
case "$mode" in apply|verify) ;; *) fail 'expected apply or verify';; esac

# Never overwrite an unrelated rule or leave duplicate rules at this priority.
existing=$(ip -4 rule show | awk -v p="$priority:" '$1 == p {$1=$1; print}')
expected="$priority: from all to $cidr lookup main"
if [[ -z "$existing" ]]; then
  [[ "$mode" == apply ]] || fail 'local DB rule is missing'
  ip -4 rule add priority "$priority" to "$cidr" lookup main || fail 'cannot install local DB rule'
elif [[ "$existing" != "$expected" ]]; then
  fail "priority $priority is already in use; inspect before changing it"
fi

# Check the real policy lookup after applying the rule. The primary NIC is
# discovered from the main table instead of assuming a fixed interface name.
main_dev=$(ip -4 route show table main default | awk 'NR == 1 {for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); break}}')
[[ -n "$main_dev" && "$main_dev" != tailscale0 ]] || fail 'no Azure primary default interface'
route=$(ip -4 route get "$probe_ip") || fail 'cannot resolve local DB route'
route_dev=$(awk 'NR == 1 {for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); break}}' <<< "$route")
[[ "$route_dev" == "$main_dev" ]] || fail 'Azure DB route does not use the primary NIC'
[[ ! " $route " =~ [[:space:]]table[[:space:]]52([[:space:]]|$) ]] || fail 'Azure DB route still uses Tailscale table 52'

echo 'SOL_DR_LOCAL_ROUTING_SUCCESS'
