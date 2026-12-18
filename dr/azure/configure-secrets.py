
import base64
import json
import os
import pathlib
import re
import subprocess
import sys
import urllib.parse
import urllib.request

import boto3

# ==========================================
# 01. 실행 환경변수 설정
# ==========================================

vault, client_id, registry, rds_host, mysql_host = sys.argv[1:6]
if not re.fullmatch(r"sol-rds-mysql[.][a-z0-9-]+[.]ap-northeast-2[.]rds[.]amazonaws[.]com", rds_host):
    sys.exit("Invalid RDS source")
if not re.fullmatch(r"[a-z0-9-]+[.]mysql[.]database[.]azure[.]com", mysql_host):
    sys.exit("Invalid Azure server")

# ==========================================
# 02. Azure Managed Identity 인증
# ==========================================

query = urllib.parse.urlencode({
    "api-version": "2018-02-01",
    "resource": "https://vault.azure.net",
    "client_id": client_id
})

url = (
    "http://169.254.169.254"
    "/metadata/identity/oauth2/token?"
    + query
)

request = urllib.request.Request(
    url,
    headers={"Metadata": "true"}
)

opener = urllib.request.build_opener(
    urllib.request.ProxyHandler({})
)

with opener.open(request, timeout=15) as response:
    token = json.load(response)["access_token"]

# ==========================================
# 03. Azure Key Vault Secret 조회
# ==========================================


def get_secret(name):

    url = (
        f"https://{vault}.vault.azure.net"
        f"/secrets/{name}?api-version=7.4"
    )

    request = urllib.request.Request(
        url,
        headers={
            "Authorization": "Bearer " + token
        }
    )

    with urllib.request.urlopen(
        request, timeout=30
    ) as response:

        return json.loads(
            json.load(response)["value"]
        )

# ==========================================
# 04. WAS 인증정보 조회 및 검증
# ==========================================


was = get_secret("sol-dr-was-config")

required = [
    "DB_USER",
    "DB_PASSWORD",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "COGNITO_USER_POOL_ID",
    "COGNITO_CLIENT_ID",
    "COGNITO_DOMAIN"
]

for key in required:
    if not isinstance(was.get(key), str) or not was[key]:
        sys.exit(f"Missing required field: {key}")

# ==========================================
# 05. Azure MySQL 접속 URL 생성
# ==========================================

if was["DB_USER"] != "sol_dr_reader":
    sys.exit("Azure DR requires sol_dr_reader in sol-dr-was-config")
db_user = urllib.parse.quote(
    was["DB_USER"], safe=""
)

db_password = urllib.parse.quote(
    was["DB_PASSWORD"], safe=""
)

database_url = (
    f"mysql+pymysql://{db_user}:{db_password}"
    f"@{mysql_host}"
    ":3306/soldining?charset=utf8mb4"
)

# ==========================================
# 06. WAS 환경변수 구성
# ==========================================

env = {
    "DEMO_MODE": "false",
    "DR_READ_ONLY": "true",
    "DR_SOURCE_HOST": rds_host,
    "CDN_IMAGE_ENABLED": "false",
    "DATABASE_URL": database_url,
    "DB_SSL_CA": "/etc/ssl/certs/ca-certificates.crt",
    "AWS_REGION": "ap-northeast-2",
    "S3_IMAGE_BUCKET": "sol-food-images-350353785437",
    "COGNITO_REGION": "ap-northeast-2"
}

for key in required[2:]:
    env[key] = was[key]

if any(
    "\n" in value or "\r" in value or "\x00" in value
    for value in env.values()
):
    sys.exit("Invalid environment value")

# ==========================================
# 07. .env.was 파일 자동 생성
# ==========================================

os.umask(0o077)

path = pathlib.Path(".env.was.tmp")

path.write_text(
    "".join(
        f"{key}={value}\n"
        for key, value in env.items()
    )
)

path.chmod(0o600)
path.replace(".env.was")

print("WAS environment configuration completed.")

# ==========================================
# 08. AWS ECR 인증정보 조회
# ==========================================

pull = get_secret("sol-dr-ecr-pull")

ecr = boto3.client(
    "ecr",
    region_name="ap-northeast-2",
    aws_access_key_id=pull["AWS_ACCESS_KEY_ID"],
    aws_secret_access_key=pull["AWS_SECRET_ACCESS_KEY"]
)

# ==========================================
# 09. ECR 인증 토큰 발급
# ==========================================

auth = ecr.get_authorization_token()[
    "authorizationData"
][0]

username, password = base64.b64decode(
    auth["authorizationToken"]
).decode().split(":", 1)

if auth["proxyEndpoint"] != "https://" + registry:
    sys.exit("Unexpected ECR registry")

# ==========================================
# 10. Docker Login 실행
# ==========================================

subprocess.run(
    [
        "docker", "login",
        "--username", username,
        "--password-stdin", registry
    ],
    input=password,
    text=True,
    check=True,
    stdout=subprocess.DEVNULL
)

print("ECR authentication completed.")
