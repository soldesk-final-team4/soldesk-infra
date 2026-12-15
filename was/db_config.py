"""Build MySQL connection settings without logging credentials."""

import json
import os
import ssl

from sqlalchemy import URL, make_url


def database_settings(demo, secret_arn=None):

    secret = None

    raw = os.getenv("DATABASE_URL")
    if secret_arn and (raw or os.getenv("DB_HOST")):
        raise RuntimeError("DB overrides are not allowed in failover mode")

    # ---------------------------------------------------------
    # 1. 로컬 개발환경 또는 직접 전달된 DB URL
    # ---------------------------------------------------------

    if raw:

        url = make_url(raw)

        if not demo and url.drivername != "mysql+pymysql":
            raise RuntimeError("Use mysql+pymysql in AWS")

    # ---------------------------------------------------------
    # 2. AWS Secrets Manager 기반 DB 접속정보 조회
    # ---------------------------------------------------------

    else:

        import boto3

        client = boto3.client(
            "secretsmanager",
            region_name=os.getenv(
                "AWS_REGION",
                "ap-northeast-2"
            )
        )

        response = client.get_secret_value(
            SecretId=secret_arn or os.environ["DB_SECRET_ARN"]
        )

        secret = json.loads(response["SecretString"])

        host = os.getenv("DB_HOST") or secret["host"]

        if (
            (secret.get("ca_pem") or secret.get("db_role") == "replica")
            and host != secret["host"]
        ):
            raise RuntimeError(
                "Replica host must match the Secret and certificate"
            )

        url = URL.create(
            "mysql+pymysql",
            username=secret["username"],
            password=secret["password"],
            host=host,
            port=int(secret.get("port", 3306)),
            database=(
                os.getenv("DB_NAME")
                or secret.get("dbname", "soldining")
            ),
            query={"charset": "utf8mb4"}
        )

    # ---------------------------------------------------------
    # 3. MySQL Connection 설정
    # ---------------------------------------------------------

    args = {}

    if url.drivername == "mysql+pymysql":

        url = url.update_query_dict({
            "charset": "utf8mb4"
        })

        args.update(
            connect_timeout=5,
            read_timeout=20,
            write_timeout=20
        )

        # -----------------------------------------------------
        # 4. AWS 환경 TLS 인증서 설정
        # -----------------------------------------------------

        if not demo:

            if secret and (secret.get("ca_pem") or secret.get("db_role") == "replica"):

                ca_pem = secret.get("ca_pem")

                if not ca_pem:
                    raise RuntimeError(
                        "Replica CA certificate is missing"
                    )

                # EC2 MySQL 자체 CA 사용
                ssl_context = ssl.create_default_context(
                    cadata=ca_pem
                )

            else:

                # AWS RDS CA 사용
                ssl_context = ssl.create_default_context(
                    cafile=os.environ.get(
                        "DB_SSL_CA",
                        "/etc/ssl/certs/rds-global-bundle.pem"
                    )
                )

            ssl_context.check_hostname = True
            ssl_context.verify_mode = ssl.CERT_REQUIRED

            args["ssl"] = ssl_context

    return url, args
