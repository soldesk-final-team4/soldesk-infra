"""Build a MySQL connection URL without logging credentials."""
import json
import os
from sqlalchemy import URL, make_url


def database_settings(demo):
    raw = os.getenv('DATABASE_URL')
    if raw:
        url = make_url(raw)
        if not demo and url.drivername != 'mysql+pymysql':
            raise RuntimeError('Use mysql+pymysql in AWS')
    else:
        import boto3
        secret = json.loads(boto3.client('secretsmanager', region_name=os.getenv('AWS_REGION', 'ap-northeast-2'))
                            .get_secret_value(SecretId=os.environ['DB_SECRET_ARN'])['SecretString'])
        url = URL.create('mysql+pymysql', username=secret['username'], password=secret['password'],
                         host=os.getenv('DB_HOST') or secret['host'], port=int(secret.get('port', 3306)),
                         database=os.getenv('DB_NAME') or secret.get('dbname', 'soldining'), query={'charset': 'utf8mb4'})
    args = {}
    if url.drivername == 'mysql+pymysql':
        url = url.update_query_dict({'charset': 'utf8mb4'})
        args.update(connect_timeout=5, read_timeout=20, write_timeout=20)
        if not demo:
            args.update(ssl_ca=os.environ.get('DB_SSL_CA', '/etc/ssl/certs/rds-global-bundle.pem'),
                        ssl_verify_cert=True, ssl_verify_identity=True)
    return url, args
