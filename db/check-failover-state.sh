#!/bin/bash
set -euo pipefail
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
PARAMETER=/soldesk/db/failover-state

if VALUE=$(aws ssm get-parameter --region "$AWS_REGION" \
    --name "$PARAMETER" --query Parameter.Value --output text 2>&1); then
    jq -e '.state == "NORMAL" and (.secret_arn | type == "string" and length > 0)' \
        <<< "$VALUE" >/dev/null || {
        echo 'DB is not NORMAL. Infrastructure/initialization blocked.' >&2
        exit 1
    }
    OUTPUTS=$(terraform -chdir=infra/aws output -json)
    EXPECTED=$(jq -er '.rds_app_secret_arn.value' <<< "$OUTPUTS")
    jq -e --arg a "$EXPECTED" '.secret_arn == $a' <<< "$VALUE" >/dev/null || {
        echo 'Active DB ARN differs from Terraform output; stop.' >&2
        exit 1
    }
elif [[ "$VALUE" == *ParameterNotFound* && "${1:-}" == allow-bootstrap ]]; then
    # First migration or full recreation only. A missing tracked parameter is an error.
    OUTPUTS=$(terraform -chdir=infra/aws output -json)
    jq -e 'has("db_failover_state_parameter_name") | not' <<< "$OUTPUTS" >/dev/null || {
        echo 'Tracked failover parameter is missing; stop.' >&2
        exit 1
    }
else
    echo 'Could not verify DB failover state; stop.' >&2
    exit 1
fi
