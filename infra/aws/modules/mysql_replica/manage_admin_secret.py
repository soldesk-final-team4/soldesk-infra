#!/usr/bin/env python3
"""Initialize a fresh replica or import the verified existing root credential."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import tempfile
import time


def run():
    p = argparse.ArgumentParser()
    p.add_argument('--secret-arn', required=True)
    p.add_argument('--mode', choices=['bootstrap', 'migrate'], required=True)
    args = p.parse_args()
    if os.geteuid() != 0:
        raise RuntimeError('Run as root')
    os.umask(0o077)
    arn = args.secret_arn
    parts = arn.split(':', 5)
    if (
        len(parts) != 6
        or parts[0] != 'arn'
        or parts[2] != 'secretsmanager'
        or not parts[5].startswith(
            'secret:SOL/mysql/replica-'
        )
    ):
        raise RuntimeError(
            'Expected replica secret ARN, not RDS secret'
        )
    directory = Path('/opt/sol-mysql/secrets')
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory.chmod(0o700)
    password_file = directory / 'root-password'
    client_file = directory / 'client.cnf'
    env = os.environ.copy()
    # Use the instance profile, never an operator's exported AWS credentials.
    for key in list(env):
        if key.startswith('AWS_'):
            env.pop(key)
    env.update(AWS_CONFIG_FILE='/dev/null', AWS_SHARED_CREDENTIALS_FILE='/dev/null',
               AWS_PAGER='', AWS_RETRY_MODE='standard', AWS_MAX_ATTEMPTS='5')

    def aws(operation, *extra):
        result = subprocess.run(['aws', '--region', parts[3], '--no-cli-pager', 'secretsmanager', operation,
                                '--secret-id', arn, '--output', 'json', *extra], env=env, capture_output=True, text=True)
        if result.returncode:
            # No AWS stdout/stderr is emitted (it may contain sensitive data).
            code = re.search(r'\(([A-Za-z]+Exception)\)', result.stderr)
            raise RuntimeError(operation + ' failed: ' +
                               (code.group(1) if code else 'AWS CLI error'))
        return json.loads(result.stdout)

    def check_password(value):
        # Both previous and new bootstrap produce 64-character hex passwords.
        if not isinstance(value, str) or not re.fullmatch(r'[0-9a-fA-F]{64}', value):
            raise RuntimeError(
                'Unexpected root password format; manual migration required')
        return value

    def current():
        value = json.loads(
            aws('get-secret-value', '--version-stage', 'AWSCURRENT')['SecretString'])
        if value.get('username') != 'root':
            raise RuntimeError('Unexpected secret username')
        return check_password(value.get('password'))

    local = check_password(password_file.read_text().strip()
                           ) if password_file.exists() else None
    if args.mode == 'migrate':
        if local is None or not client_file.is_file():
            raise RuntimeError(
                'Existing root password/client file missing; do not generate a replacement')
        expected = '[client]\nuser=root\npassword=' + local + '\n'
        if client_file.read_text() != expected:
            raise RuntimeError(
                'Local credential files differ; manual reconciliation required')
        result = subprocess.run(['docker', 'exec', 'sol-mysql-replica', 'mysql', '--defaults-extra-file=/run/secrets/mysql-client.cnf',
                                '-N', '-e', 'SELECT CURRENT_USER();'], capture_output=True, text=True)
        if result.returncode or not result.stdout.strip().startswith('root@'):
            raise RuntimeError(
                'Existing MySQL root login failed; secret not modified')
    else:
        # Never initialize credentials over an existing database or volume.
        if subprocess.run(['docker', 'info'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
            raise RuntimeError('Docker daemon unavailable; refusing bootstrap')
        for kind, name in [('container', 'sol-mysql-replica'), ('volume', 'sol-mysql-replica-data')]:
            if subprocess.run(['docker', kind, 'inspect', name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
                raise RuntimeError(
                    'Existing MySQL container/volume detected; use migrate mode')

    for attempt in range(18):
        try:
            versions = aws('list-secret-version-ids',
                           '--include-deprecated').get('Versions', [])
            break
        except RuntimeError:
            if attempt == 17:
                raise
            time.sleep(5)
    if versions:
        password = current()
        if local is not None and not secrets.compare_digest(local, password):
            raise RuntimeError(
                'Secret and local root password differ; neither was overwritten')
    else:
        password = local or secrets.token_hex(32)
        # Stable initial token avoids creating another version on a retry.
        token = hashlib.sha256((arn + ':initial-root-v1').encode()).hexdigest()
        with tempfile.TemporaryDirectory(prefix='sol-secret-', dir='/run') as tmp:
            payload = Path(tmp) / 'value.json'
            payload.write_text(json.dumps(
                {'username': 'root', 'password': password}))
            aws('put-secret-value', '--client-request-token',
                token, '--secret-string', 'file://' + str(payload))
        if not secrets.compare_digest(password, current()):
            raise RuntimeError(
                'Secret verification failed; local files not modified')
    if args.mode == 'bootstrap':
        password_file.write_text(password + '\n')
        client_file.write_text(
            '[client]\nuser=root\npassword=' + password + '\n')
        password_file.chmod(0o600)
        client_file.chmod(0o600)
    print('Replica administrator secret verified (' +
          args.mode + '); password not printed.')


if __name__ == '__main__':
    try:
        run()
    except Exception as exc:
        # Avoid traceback / raw exception messages from JSON parsers or IO.
        import sys
        print(str(exc) if isinstance(exc, RuntimeError)
              else 'Secret setup failed (' + type(exc).__name__ + ')', file=sys.stderr)
        sys.exit(1)
