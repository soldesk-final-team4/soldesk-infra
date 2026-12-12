#!/bin/bash
# Verify the live environment and a real approval, not a user-supplied boolean.
set -euo pipefail
: "${GITHUB_REPOSITORY:?}" "${GH_TOKEN:?}" "${GITHUB_ACTOR:?}"
ENV_NAME=db-failback-approval
OP=${1:?config or approval}
fail() { echo "ERROR: $*" >&2; exit 1; }
api() { gh api -H 'Accept: application/vnd.github+json' "$@"; }
[[ "${GITHUB_REF:-}" == refs/heads/main && "${GITHUB_EVENT_NAME:-}" == workflow_dispatch &&
   "${GITHUB_RUN_ATTEMPT:-}" == 1 ]] || fail 'Approval requires a fresh main workflow_dispatch.'
[[ "${GITHUB_TRIGGERING_ACTOR:-$GITHUB_ACTOR}" == "$GITHUB_ACTOR" ]] || fail 'Unexpected triggering actor.'
config=$(api "repos/$GITHUB_REPOSITORY/environments/$ENV_NAME") || fail 'Approval environment missing or inaccessible.'
ids=$(jq -ce '
  [.protection_rules[]? | select(.type == "required_reviewers" and .prevent_self_review == true)] |
  select(length == 1) | .[0].reviewers |
  select(length > 0 and all(.[]; .type == "User" and (.reviewer.id | type == "number"))) |
  map(.reviewer.id)' <<< "$config") || fail 'Individual required reviewers and prevent-self-review must be configured.'
# Check that at least one configured reviewer can be different from the requester.
actor_id=$(api "users/$GITHUB_ACTOR" | jq -er .id)
jq -e --argjson actor "$actor_id" 'any(.[]; . != $actor)' <<< "$ids" >/dev/null || fail 'No independent reviewer available.'
case "$OP" in
  config) echo 'Approval configuration verified.' ;;
  approval)
    : "${GITHUB_RUN_ID:?}"
    env_id=$(jq -er .id <<< "$config")
    history=$(api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/approvals") || fail 'Cannot read approval history.'
    reviewer=$(jq -er --argjson ids "$ids" --argjson actor "$actor_id" --argjson env "$env_id" '
      [.[] | select(any(.environments[]?; .id == $env))] |
      select(all(.[]; .state != "rejected")) |
      map(select(.state == "approved" and .user.type == "User" and .user.id != $actor and (.user.id as $id | $ids | index($id) != null))) |
      last | .user.login | select(type == "string" and test("^[A-Za-z0-9][A-Za-z0-9-]{0,38}$"))' <<< "$history") || fail 'No independent required-reviewer approval for this run.'
    permission=$(api "repos/$GITHUB_REPOSITORY/collaborators/$reviewer/permission") || fail 'Cannot verify reviewer repository permission.'
    jq -e '.permission == "admin"' <<< "$permission" >/dev/null || fail 'Reviewer is not a repository administrator.'
    printf '%s\n' "$reviewer"
    ;;
  *) fail 'Expected config or approval.' ;;
esac
