#!/bin/bash
# Run with a repository administrator's authenticated gh CLI, NOT the Lambda dispatch token.
# Usage: bash scripts/configure-failback-approval.sh ADMIN_LOGIN [OTHER_ADMIN_LOGIN ...]
set -euo pipefail
REPO=${FAILBACK_REPOSITORY:-soldesk-final-team4/soldesk-infra}
ENV_NAME=db-failback-approval
fail() { echo "ERROR: $*" >&2; exit 1; }
api() { gh api -H 'Accept: application/vnd.github+json' "$@"; }
[[ $# -ge 1 && $# -le 6 ]] || fail 'Supply one to six repository admin logins.'
repo=$(api "repos/$REPO")
jq -e '.permissions.admin == true and .default_branch == "main"' <<< "$repo" >/dev/null || fail 'Repository admin access and main default branch required.'
# Free/Team required reviewers are available on public repositories; private repos need a supporting plan.
reviewers='[]'
for login in "$@"; do
  [[ "$login" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] || fail 'Invalid GitHub login.'
  p=$(api "repos/$REPO/collaborators/$login/permission")
  id=$(jq -er 'select(.permission == "admin" and .user.type == "User") | .user.id' <<< "$p") || fail "$login is not a repository admin."
  reviewers=$(jq -c --argjson id "$id" '. + [{type:"User",id:$id}] | unique_by(.id)' <<< "$reviewers")
done
# The execution workflow independently enforces main, rejects missing rules and verifies review history.
# The environment is dedicated to Failback; this sets its required reviewers.
jq -cn --argjson reviewers "$reviewers" '{wait_timer:0,prevent_self_review:true,reviewers:$reviewers}' |
  api --method PUT "repos/$REPO/environments/$ENV_NAME" --input - >/dev/null
config=$(api "repos/$REPO/environments/$ENV_NAME")
jq -e --argjson wanted "$reviewers" '
  [.protection_rules[]? | select(.type == "required_reviewers" and .prevent_self_review == true)] |
  length == 1 and ((.[0].reviewers | map({type,id:.reviewer.id}) | sort_by(.id)) == ($wanted | sort_by(.id)))' <<< "$config" >/dev/null || fail 'Required reviewers not active; check repository plan and permissions.'
echo 'Failback approval environment configured and verified.'
