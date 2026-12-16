"""Read-only detector + one-shot GitHub dispatch. Never promotes a DB itself."""
import datetime as dt
import json
import os
import time
import urllib.request
import uuid

import boto3
from botocore.exceptions import ClientError

UTC = dt.timezone.utc
TABLE = os.environ['CONTROL_TABLE']
KEY = {'id': {'S': 'control'}}
REPLICA = os.environ['REPLICA_ID']
DDB = boto3.client('dynamodb')
CW = boto3.client('cloudwatch')
SSM = boto3.client('ssm')
RDS = boto3.client('rds')
SECRETS = boto3.client('secretsmanager')


def control():
    return DDB.get_item(TableName=TABLE, Key=KEY, ConsistentRead=True).get('Item', {})


def transition(old, new, generation, extra=None):
    values = {':old': {'S': old}, ':new': {'S': new}, ':g': {'S': generation}}
    expr = 'SET #s = :new'
    if extra:
        values.update(extra)
        expr += ', dispatch_id = :d, expires_at = :e'
    try:
        DDB.update_item(TableName=TABLE, Key=KEY, UpdateExpression=expr,
                        ConditionExpression='#s = :old AND generation = :g',
                        ExpressionAttributeNames={'#s': 'status'}, ExpressionAttributeValues=values)
        return True
    except ClientError as exc:
        if exc.response['Error']['Code'] == 'ConditionalCheckFailedException':
            return False
        raise


def recent_signal(armed_after, now, wanted, count):
    """Require recent distinct buckets; missing/unknown/mixed buckets never pass."""
    points = CW.get_metric_statistics(
        Namespace='SOL-Dining/Database', MetricName='AutoFailoverSignal',
        Dimensions=[{'Name': 'ReplicaInstanceId', 'Value': REPLICA}],
        StartTime=dt.datetime.fromtimestamp(now - 600, UTC),
        EndTime=dt.datetime.fromtimestamp(now, UTC), Period=60,
        Statistics=['Minimum', 'Maximum'])['Datapoints']
    points = sorted((p for p in points if armed_after <= p['Timestamp'].timestamp() <= now),
                    key=lambda p: p['Timestamp'], reverse=True)[:count]
    if len(points) != count or now - points[0]['Timestamp'].timestamp() > 180:
        return False
    if any(p['Minimum'] != wanted or p['Maximum'] != wanted for p in points):
        return False
    times = [p['Timestamp'].timestamp() for p in points]
    return all(0 < a - b <= 180 for a, b in zip(times, times[1:]))


def normal_and_fenceable():
    state = json.loads(SSM.get_parameter(Name=os.environ['STATE_PARAMETER'])['Parameter']['Value'])
    if state != {'state': 'NORMAL', 'secret_arn': os.environ['RDS_APP_ARN']}:
        return False
    db = RDS.describe_db_instances(DBInstanceIdentifier=os.environ['RDS_ID'])['DBInstances'][0]
    return db['DBInstanceStatus'] == 'available' and not db.get('PendingModifiedValues')


def dispatch(token, dispatch_id):
    url = ('https://api.github.com/repos/' + os.environ['GITHUB_REPOSITORY'] +
           '/actions/workflows/db-failover.yml/dispatches')
    payload = {'ref': 'main', 'inputs': {'failover_type': 'unplanned',
               'confirm_failover': 'ACCEPT_DATA_LOSS', 'execution': 'automatic',
               'dispatch_id': dispatch_id}}
    req = urllib.request.Request(url, data=json.dumps(payload).encode(), method='POST', headers={
        'Authorization': 'Bearer ' + token, 'Accept': 'application/vnd.github+json',
        'Content-Type': 'application/json', 'X-GitHub-Api-Version': '2026-03-10',
        'User-Agent': 'SOL-Dining-DB-AutoFailover'})
    with urllib.request.urlopen(req, timeout=10) as response:
        if response.status not in (200, 204):
            raise RuntimeError('Unexpected dispatch response')


def evaluate():
    item = control()
    status = item.get('status', {}).get('S')
    if status not in ('ARMED', 'READY') or item.get('replica_id', {}).get('S') != REPLICA:
        return {'result': 'disabled-or-consumed'}
    now = int(time.time())
    generation = item['generation']['S']
    armed_after = int(item['armed_after']['N'])
    if not normal_and_fenceable():
        return {'result': 'not-normal-or-not-fenceable'}
    if status == 'ARMED':
        if recent_signal(armed_after, now, 0, 2):
            transition('ARMED', 'READY', generation)
            return {'result': 'healthy-baseline-observed'}
        return {'result': 'awaiting-healthy-baseline'}
    if not recent_signal(armed_after, now, 1, 3):
        return {'result': 'no-confirmed-candidate'}
    token = SECRETS.get_secret_value(SecretId=os.environ['TOKEN_SECRET_ARN'])['SecretString'].strip()
    if not token or any(c.isspace() for c in token):
        raise RuntimeError('GitHub credential missing or malformed')
    dispatch_id = str(uuid.uuid4())
    if not transition('READY', 'DISPATCHED', generation,
                      {':d': {'S': dispatch_id}, ':e': {'N': str(now + 600)}}):
        return {'result': 'control-changed'}
    try:
        # Recheck after the atomic claim. A queued job also checks the same claim.
        current = control()
        if (current.get('dispatch_id', {}).get('S') != dispatch_id or
                current.get('status', {}).get('S') != 'DISPATCHED' or not normal_and_fenceable()):
            return {'result': 'dispatch-aborted'}
        dispatch(token, dispatch_id)
    except Exception as exc:
        # Ambiguous HTTP outcomes must NOT trigger another promotion request.
        print('Dispatch failed or ambiguous:', type(exc).__name__)
        transition('DISPATCHED', 'DISPATCH_FAILED', generation)
        raise RuntimeError('Dispatch failed; automatic retry blocked') from None
    print('Workflow dispatch accepted:', dispatch_id)
    return {'result': 'dispatched', 'dispatch_id': dispatch_id}


def lambda_handler(event, context):
    result = evaluate()
    print(json.dumps(result, sort_keys=True))
    return result
