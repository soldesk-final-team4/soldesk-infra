#!/bin/bash
# Read-only inspection, including during a failover. No SSM Run Command or secrets.
set -euo pipefail
cd "$(dirname "$0")/.."
export AWS_REGION=${AWS_REGION:-ap-northeast-2}
awsr() { aws --region "$AWS_REGION" --no-cli-pager "$@"; }
tf=$(terraform -chdir=infra/aws output -json)
out() { jq -er --arg k "$1" '.[$k].value | select(type == "string" and length>0)' <<< "$tf"; }
id=$(out mysql_replica_instance_id)
table=$(out db_auto_failover_table)
db=$(out rds_instance_id)
normal=$(jq -er '.security_group_ids.value.rds' <<< "$tf")
quarantine=$(out rds_quarantine_security_group_id)
recovery=$(out rds_recovery_security_group_id)
param=$(out db_failover_state_parameter_name)
rds_app=$(out rds_app_secret_arn)
ec2_app=$(out mysql_replica_app_secret_arn)
printf 'UTC %s  region=%s  replica=%s  rds=%s\n' "$(date -u +%FT%TZ)" "$AWS_REGION" "$id" "$db"
route=$(awsr ssm get-parameter --name "$param" --query Parameter.Value --output text)
jq -e --arg rds "$rds_app" --arg ec2 "$ec2_app" '
  {state,failover_run_id,route:(if .secret_arn==$rds then "RDS" elif .secret_arn==$ec2 then "EC2" else "UNKNOWN" end)}' <<< "$route"
control=$(awsr dynamodb get-item --table-name "$table" --key '{"id":{"S":"control"}}' --consistent-read --output json)
if [[ -z "$control" ]]; then control='{}'; fi
jq -e --arg id "$id" '
  if .Item then .Item | {control:.status.S, replica_matches:(.replica_id.S==$id),
                          armed_after:.armed_after.N, dispatch_id:.dispatch_id.S, expires_at:.expires_at.N}
  else {control:"ABSENT"} end' <<< "$control"
awsr rds describe-db-instances --db-instance-identifier "$db" --query 'DBInstances[0]' --output json |
    jq -e --arg normal "$normal" --arg quarantine "$quarantine" --arg recovery "$recovery" '
      {rds:.DBInstanceStatus,pending:(.PendingModifiedValues|keys),groups:[.VpcSecurityGroups[] |
       {id:.VpcSecurityGroupId,status:.Status,role:(if .VpcSecurityGroupId==$quarantine then "QUARANTINE"
        elif .VpcSecurityGroupId==$normal then "NORMAL"
        elif .VpcSecurityGroupId==$recovery then "RECOVERY" else "OTHER" end)}]}'
echo 'AutoFailoverSignal: UTC / min / max / samples  (-1 unknown, 0 healthy, 1 candidate)'
awsr cloudwatch get-metric-statistics --namespace SOL-Dining/Database --metric-name AutoFailoverSignal \
    --dimensions "Name=ReplicaInstanceId,Value=$id" --period 60 --statistics Minimum Maximum SampleCount \
    --start-time "$(date -u -d '15 minutes ago' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --output json |
    jq -r 'if (.Datapoints|length)==0 then "No recent samples" else
        .Datapoints|sort_by(.Timestamp)[]|[.Timestamp,.Minimum,.Maximum,.SampleCount]|@tsv end'
echo 'Check the DB Failover run too. ABSENT or DISPATCHED alone does not establish the active writer.'
