#!/usr/bin/env python3
"""Read-only SOL-Dining database monitoring; executed on the MySQL EC2 host."""
import json
import os
from pathlib import Path
import re
import subprocess
import time

REGION = os.environ.get('AWS_REGION', 'ap-northeast-2')
NAMESPACE = 'SOL-Dining/Database'
CONTAINER = 'sol-mysql-replica'
BASE = Path('/opt/sol-mysql')
NAMES = ('RdsStatusCode', 'RdsSqlHealthy', 'RdsWritable', 'Ec2ContainerRunning',
         'Ec2SqlHealthy', 'Ec2Writable', 'ReplicationDirection', 'ReplicationChannel',
         'ReplicationIoHealthy', 'ReplicationSqlHealthy', 'ReplicationLagSeconds',
         'ReplicationIoError', 'ReplicationSqlError')
READ_ONLY_QUERY = 'SELECT @@read_only, @@super_read_only;'
REPLICA_QUERY = r'SHOW REPLICA STATUS\G'
TRANSPORT_ERRORS = (2002, 2003, 2013, 2055)  # also checked by promote-replica.sh


def run(args, data=None, timeout=15):
    try:
        p = subprocess.run(args, input=data, text=True, capture_output=True,
                           timeout=timeout, check=False)
        return p.stdout.strip() if p.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def aws(*args):
    return run(['aws', '--region', REGION, '--no-cli-pager', '--cli-connect-timeout', '3',
                '--cli-read-timeout', '5', *args], timeout=18)


def decoded(value):
    try:
        return json.loads(value) if value is not None else None
    except (TypeError, ValueError):
        return None


def mysql_probe(args, cnf):
    """Return the result and a numeric MySQL errno. Never log stderr or cnf."""
    try:
        p = subprocess.run(args, input=cnf, capture_output=True, text=True, timeout=12, check=False)
    except (OSError, subprocess.TimeoutExpired, UnicodeError):
        return None, -1
    if p.returncode == 0:
        return p.stdout.strip(), 0
    errors = re.findall(r'^ERROR ([0-9]{4,5}) \([0-9A-Z]{5}\):', p.stderr, re.MULTILINE)
    return None, int(errors[0]) if p.returncode == 1 and len(errors) == 1 else -1


def rds_quarantined(db):
    """1 = known quarantine only, 0 = normal only, -1 = unknown/transitioning."""
    quarantine = os.environ.get('RDS_QUARANTINE_SG', '')
    normal = os.environ.get('RDS_NORMAL_SG', '')
    groups = db.get('VpcSecurityGroups')
    endpoint = db.get('Endpoint')
    if (not quarantine or not normal or normal == quarantine or
            db.get('DBInstanceIdentifier') != os.environ['RDS_ID'] or
            not isinstance(endpoint, dict) or endpoint.get('Address') != os.environ['RDS_HOST'] or
            endpoint.get('Port') != 3306 or db.get('PendingModifiedValues') != {} or
            not isinstance(groups, list) or len(groups) != 1 or
            not isinstance(groups[0], dict) or groups[0].get('Status') != 'active'):
        return -1
    return {normal: 0, quarantine: 1}.get(groups[0].get('VpcSecurityGroupId'), -1)


def expected_replica(fields, read_only):
    """Bind the candidate to the same standby and source as promotion preflight."""
    if not fields or read_only != '1\t1' or (BASE / 'promotion-started').exists():
        return False
    try:
        uuid = (BASE / 'replication-complete').read_text().strip()
    except (OSError, UnicodeError):
        return False
    return bool(uuid and fields.get('Source_UUID') == uuid and
                fields.get('Source_Host') == os.environ['RDS_HOST'] and
                fields.get('Source_Port') == '3306' and
                fields.get('Source_User') == 'soldining_repl' and
                fields.get('Replicate_Wild_Do_Table') == 'soldining.%')


def writable(line):
    return {'0\t0': 1, '1\t1': 0, '1\t0': 0, '0\t1': 0}.get(line.strip(), -1)


def mysql_result(value):
    if value is None:
        return None

    if not value.strip():
        return {}

    lines = value.splitlines()
    fields = {}

    # 다중 복제 채널은 지원하지 않음
    if sum('row ****************' in line for line in lines) > 1:
        return None

    for line in lines:
        match = re.match(
            r'^\s*([A-Za-z0-9_]+):\s*(.*?)\s*$',
            line
        )

        if match:
            fields[match[1]] = match[2]

    if 'Replica_IO_Running' not in fields:
        return None

    return fields


def number(value):
    return int(value) if value is not None and value.isascii() and value.isdigit() else -1


def replication(m, fields):
    if fields is None:
        return
    m['ReplicationChannel'] = int(bool(fields))
    if not fields:
        return
    for metric, field, error_field in (
        ('ReplicationIoHealthy', 'Replica_IO_Running', 'Last_IO_Errno'),
        ('ReplicationSqlHealthy', 'Replica_SQL_Running', 'Last_SQL_Errno'),
    ):
        status, errno = fields.get(field), number(fields.get(error_field))
        m[metric] = -1 if status is None or errno < 0 else int(status == 'Yes' and errno == 0)
    m['ReplicationIoError'] = number(fields.get('Last_IO_Errno'))
    m['ReplicationSqlError'] = number(fields.get('Last_SQL_Errno'))
    m['ReplicationLagSeconds'] = number(fields.get('Seconds_Behind_Source'))


def collect():
    m = dict.fromkeys(NAMES, -1)
    # Extra evidence is written only to the local systemd journal.
    m.update(RdsQuarantined=-1, RdsProbeError=-1, ReplicaVerified=0, ReplicationIoConnecting=-1)
    state = aws('ssm', 'get-parameter', '--name', '/soldesk/db/failover-state',
                '--query', 'Parameter.Value', '--output', 'text')
    state = decoded(state)
    state = state.get('state') if isinstance(state, dict) else None
    if state == 'NORMAL':
        m['ReplicationDirection'] = 1
    elif state in ('EC2_PRIMARY', 'RECOVERING_RDS'):
        m['ReplicationDirection'] = 2 if (
            BASE / 'failback-reverse-ready').is_file() else 0
    elif state in ('FAILING_OVER', 'FAILING_BACK'):
        # planned transition; do not claim replication is healthy
        m['ReplicationDirection'] = 0

    inspect = run(['docker', 'inspect', '--format',
                  '{{.State.Running}}', CONTAINER], timeout=5)
    if inspect == 'true':
        m['Ec2ContainerRunning'] = 1
    elif inspect == 'false':
        m['Ec2ContainerRunning'] = 0
    else:
        # Differentiate missing container from a failed Docker API query.
        ids = run(['docker', 'ps', '-a', '--filter',
                  'name=^/sol-mysql-replica$', '--format', '{{.Names}}'], timeout=5)
        if ids == '':
            m['Ec2ContainerRunning'] = 0
    ec2_fields = None
    if m['Ec2ContainerRunning'] == 1:
        local = [
            'docker',
            'exec',
            CONTAINER,
            'mysql',
            '--defaults-extra-file=/run/secrets/mysql-client.cnf',
            '-B'
        ]
        # MySQL 접속 및 Read Only 확인
        probe = run(
            local + ['-N', '-e', READ_ONLY_QUERY]
        )
        m['Ec2SqlHealthy'] = int(probe is not None)
        if probe is not None:
            m['Ec2Writable'] = writable(probe)
            # 정방향 복제 상태 조회
            if m['ReplicationDirection'] == 1:
                replica_status = run(
                    local + [
                        '--column-names',
                        '-e',
                        REPLICA_QUERY
                    ]
                )
                ec2_fields = mysql_result(replica_status)
                m['ReplicaVerified'] = int(expected_replica(ec2_fields, probe))
                if ec2_fields:
                    m['ReplicationIoConnecting'] = int(ec2_fields.get('Replica_IO_Running') == 'Connecting')
    elif m['Ec2ContainerRunning'] == 0:
        m['Ec2SqlHealthy'] = 0
    db = decoded(aws('rds', 'describe-db-instances', '--db-instance-identifier', os.environ['RDS_ID'],
                     '--query', 'DBInstances[0]', '--output', 'json'))
    rds = db.get('DBInstanceStatus') if isinstance(db, dict) else None
    if rds and rds != 'None':
        m['RdsQuarantined'] = rds_quarantined(db)
        m['RdsStatusCode'] = {'available': 1, 'stopped': 2,
                              'starting': 3, 'stopping': 4}.get(rds, 0)
    rds_fields = None
    if rds == 'available' and m['Ec2ContainerRunning'] == 1:
        raw = aws('secretsmanager', 'get-secret-value', '--secret-id', os.environ['RDS_SECRET_ARN'],
                  '--query', 'SecretString', '--output', 'text')
        secret = decoded(raw)
        if isinstance(secret, dict) and all(isinstance(secret.get(k), str) for k in ('username', 'password')):
            # Feed the existing admin credential over stdin; never put it in argv, logs or SSM parameters.
            cnf = '[client]\nuser=' + json.dumps(
                secret['username']) + '\npassword=' + json.dumps(secret['password']) + '\n'
            shell = '''set -eu
umask 077
f=$(mktemp /tmp/sol-monitor.XXXXXX)
trap 'rm -f "$f"' EXIT
cat > "$f"
mysql --defaults-extra-file="$f" --host="$1" --port=3306 --protocol=TCP --ssl-mode=VERIFY_IDENTITY --ssl-ca=/etc/sol-tls/rds-global-bundle.pem --connect-timeout=5 -B "$3" -e "$2"
'''
            remote = ['docker', 'exec', '-i', CONTAINER, 'sh',
                      '-c', shell, 'sol-monitor', os.environ['RDS_HOST']]
            probe, m['RdsProbeError'] = mysql_probe(remote + [READ_ONLY_QUERY, '--skip-column-names'], cnf)
            m['RdsSqlHealthy'] = int(probe is not None)
            if probe is not None:
                m['RdsWritable'] = writable(probe)
                # 역방향 복제 상태 조회
                if m['ReplicationDirection'] == 2:
                    replica_status = run(
                        remote + [
                            REPLICA_QUERY,
                            '--column-names'
                        ],
                        data=cnf,
                        timeout=12
                    )
                    rds_fields = mysql_result(replica_status)
    if m['ReplicationDirection'] == 1:
        replication(m, ec2_fields)
    elif m['ReplicationDirection'] == 2:
        replication(m, rds_fields)
    m['CollectorTimestamp'] = int(time.time())
    return m


def auto_failover_signal(m):
    """0 healthy baseline, 1 transport-failure candidate, -1 unknown/unsafe.

    RDS API must still report available so the existing controller can fence it.
    Tracked replication can survive an SG change while new connections time out.
    Only the exact, active quarantine SG permits that exception.
    """
    required = {'ReplicationDirection': 1, 'RdsStatusCode': 1,
                'Ec2ContainerRunning': 1, 'Ec2SqlHealthy': 1, 'Ec2Writable': 0,
                'ReplicationChannel': 1, 'ReplicationSqlHealthy': 1,
                'ReplicationSqlError': 0, 'ReplicaVerified': 1}
    if any(m.get(key) != value for key, value in required.items()):
        return -1
    isolated = m.get('RdsQuarantined')
    io_errno = m.get('ReplicationIoError')
    streaming = m.get('ReplicationIoHealthy') == 1 and io_errno == 0
    connecting = m.get('ReplicationIoConnecting') == 1 and m.get('ReplicationIoHealthy') == 0
    if (isolated == 0 and m.get('RdsSqlHealthy') == 1 and m.get('RdsWritable') == 1 and
            m.get('RdsProbeError') == 0 and streaming):
        return 0
    if (isolated not in (0, 1) or m.get('RdsSqlHealthy') != 0 or m.get('RdsWritable') != -1 or
            m.get('RdsProbeError') not in TRANSPORT_ERRORS):
        return -1
    if connecting and io_errno in TRANSPORT_ERRORS:
        return 1
    if isolated == 1 and (streaming or (connecting and io_errno == 0)):
        return 1
    return -1


def main():
    values = collect()
    data = [{'MetricName': k, 'Dimensions': [{'Name': 'Service', 'Value': 'SOL-Dining'}],
             'Value': v, 'Unit': 'Seconds' if k in ('CollectorTimestamp', 'ReplicationLagSeconds') else 'None'}
            for k, v in values.items() if k in NAMES or k == 'CollectorTimestamp']
    # Keep existing YACE dimensions/metrics unchanged. The detector has its own series.
    replica_id = os.environ.get('REPLICA_ID')
    if replica_id:
        values['AutoFailoverSignal'] = auto_failover_signal(values)
        data.append({'MetricName': 'AutoFailoverSignal',
                     'Dimensions': [{'Name': 'ReplicaInstanceId', 'Value': replica_id}],
                     'Value': values['AutoFailoverSignal'], 'Unit': 'None'})
    result = aws('cloudwatch', 'put-metric-data', '--namespace',
                 NAMESPACE, '--metric-data', json.dumps(data))
    if result is None:
        raise SystemExit(
            'CloudWatch PutMetricData failed (check instance role / network).')
    print(json.dumps(values, sort_keys=True))


if __name__ == '__main__':
    main()
