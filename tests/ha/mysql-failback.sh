#!/bin/bash
# Disposable local MySQL pair. No AWS APIs, published ports or real secrets.
# Exercises the remote script, mapping only RDS procedures to native MySQL.
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/../.."
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS DOCKER_TLS_VERIFY DOCKER_CERT_PATH
export DOCKER_HOST=unix:///var/run/docker.sock
work=$(mktemp -d)
export TEST_BASE=$work/base TEST_EC2=sol-test-ec2-$$ RDS_HOST=sol-test-rds-$$
network=sol-test-net-$$
cleanup() {
    for id in "${ec2:-}" "${rds:-}"; do
        if [[ -n "$id" ]]; then docker rm -fv "$id" >/dev/null; fi
    done
    if [[ -n "${net_id:-}" ]]; then docker network rm "$net_id" >/dev/null; fi
    rm -rf "$work"
}
trap cleanup EXIT
net_id=$(docker network create --internal "$network")
start() {
    local name=$1 sid=$2 log=$3
    shift 3
    docker run -d --name "$name" --network "$network" \
      -e MYSQL_ALLOW_EMPTY_PASSWORD=yes -e MYSQL_ROOT_HOST=localhost \
      mysql:8.4 --server-id="$sid" --log-bin="$log" --innodb-buffer-pool-size=64M \
      --replicate-wild-do-table=soldining.% "$@"
}
ec2=$(start "$TEST_EC2" 2002 mysql-bin --replicate-do-db=soldining)
rds=$(start "$RDS_HOST" 1001 mysql-bin-changelog)
sql() { docker exec -i "$1" mysql --default-character-set=utf8mb4 -uroot -N -B -e "$2"; }
for id in "$ec2" "$rds"; do
    for _ in {1..120}; do
        [[ $(sql "$id" 'SELECT @@port;' 2>/dev/null) == 3306 ]] && break
        sleep 1
    done
    [[ $(sql "$id" 'SELECT @@port;') == 3306 ]]
    docker exec -i "$id" mysql --default-character-set=utf8mb4 -uroot < db/schema.sql
    sql "$id" "INSERT INTO soldining.restaurants(owner_sub,name,region,category,address) VALUES('demo','한식','서울','A','test');"
done
# Generate a test-only TLS identity for the original primary.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$RDS_HOST" \
    -addext "subjectAltName=DNS:$RDS_HOST" -keyout "$work/key" -out "$work/cert" 2>/dev/null
docker cp "$work/cert" "$rds:/tmp/ha.crt"
docker cp "$work/key" "$rds:/tmp/ha.key"
docker exec "$rds" chown mysql:mysql /tmp/ha.crt /tmp/ha.key
docker cp "$work/cert" "$ec2:/tmp/ha.crt"
docker exec "$ec2" chmod 644 /tmp/ha.crt
docker exec "$ec2" sh -c 'umask 077; mkdir -p /run/secrets; printf "[client]\nuser=root\n" >/run/secrets/mysql-client.cnf'
export AWS_REGION=test RDS_SECRET_ARN=admin RDS_APP_SECRET_ARN=app FORWARD_SECRET=forward REVERSE_SECRET=reverse
export REPLICA_IP
REPLICA_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$ec2")
export TEST_PASSWORD
TEST_PASSWORD="$(openssl rand -hex 14)Aa1!"
sql "$rds" "SET GLOBAL ssl_cert='/tmp/ha.crt'; SET GLOBAL ssl_key='/tmp/ha.key';
ALTER INSTANCE RELOAD TLS;
CREATE USER 'admin'@'%' IDENTIFIED BY '$TEST_PASSWORD' REQUIRE SSL;
GRANT ALL ON *.* TO 'admin'@'%';
CREATE USER 'soldining_repl'@'%' IDENTIFIED BY '$TEST_PASSWORD' REQUIRE SSL;
GRANT REPLICATION SLAVE, REPLICATION CLIENT ON *.* TO 'soldining_repl'@'%';
CREATE USER 'soldining_app'@'%' IDENTIFIED BY '$TEST_PASSWORD' REQUIRE SSL;
GRANT SELECT,INSERT,UPDATE,DELETE ON soldining.* TO 'soldining_app'@'%';
SET GLOBAL read_only=ON;"
mkdir "$TEST_BASE"
touch "$TEST_BASE"/{bootstrap-complete,promotion-started,primary-promoted}
sql "$rds" 'SELECT @@server_uuid;' > "$TEST_BASE/replication-complete"
# Inject adapters into a temporary copy only. Never use the EC2 working directory.
cat > "$work/adapters" <<'ADAPTERS'
sm() {
    local user
    case "$1:$3" in
        get-secret-value:admin) user=admin ;;
        get-secret-value:app) user=soldining_app ;;
        get-secret-value:forward) user=soldining_repl ;;
        put-secret-value:reverse) return 0 ;;
        *) return 1 ;;
    esac
    printf '{"username":"%s","password":"%s","host":"%s","port":3306,"dbname":"soldining"}\n' \
        "$user" "$TEST_PASSWORD" "$RDS_HOST"
}
rds_mysql() {
    if [[ $# == 0 ]]; then
        # Only the external-source call uses stdin without client options.
        sed -E "s/^CALL mysql.rds_set_external_source\\('([^']+)',3306,'([^']+)','([^']+)','([^']+)',([0-9]+),1\\);$/CHANGE REPLICATION SOURCE TO SOURCE_HOST='\\1', SOURCE_USER='\\2', SOURCE_PASSWORD='\\3', SOURCE_LOG_FILE='\\4', SOURCE_LOG_POS=\\5, SOURCE_SSL=1;/" | native_mysql
        return
    fi
    case "${2:-}" in
        'CALL mysql.rds_start_replication;') native_mysql -e 'START REPLICA;' ;;
        'CALL mysql.rds_stop_replication;') native_mysql -e 'STOP REPLICA;' ;;
        'CALL mysql.rds_reset_external_source;') native_mysql -e 'RESET REPLICA ALL;' ;;
        'CALL mysql.rds_set_configuration('* ) return 0 ;;
        *) native_mysql "$@" ;;
    esac
}
ADAPTERS
# shellcheck disable=SC2016
sed -e 's|^BASE=.*|BASE=$TEST_BASE|' -e 's|^CONTAINER=.*|CONTAINER=$TEST_EC2|' \
    -e 's|^CA=.*|CA=/tmp/ha.crt|' -e '/^sm() {/d' -e 's/^rds_mysql() {/native_mysql() {/' \
    -e "/^native_mysql() {/r $work/adapters" db/failback-mysql.sh > "$work/remote"
remote() {
    MODE=$1 RUN_ID=$2 APPROVED_RUN_ID=${3:-} bash "$work/remote"
}
remote guard 100-1
export SNAPSHOT_PROOF
SNAPSHOT_PROOF=$(printf 'snapshot-100' | sha256sum | cut -d' ' -f1)
remote snapshot-check 90-1
sql "$rds" "UPDATE soldining.restaurants SET name='during snapshot' WHERE id=1;"
if remote review 90-1 > "$work/blocked" 2>&1; then exit 1; fi
grep -Fq 'soldining changed during snapshot' "$work/blocked"
[[ ! -e "$TEST_BASE/failback-review-ready" ]]
echo 'PASS: changed business data during simulated snapshot blocked.'
sql "$rds" "UPDATE soldining.restaurants SET name='한식' WHERE id=1;"
remote snapshot-check 100-1
[[ -s "$TEST_BASE/failback-reviews/before-100-1/failback-snapshot-pending" ]]
# Simulate non-business writes and rotations during the snapshot window.
sql "$rds" "FLUSH BINARY LOGS; CREATE DATABASE sample_admin;
    CREATE TABLE sample_admin.events(id INT PRIMARY KEY);
    FLUSH BINARY LOGS; INSERT INTO sample_admin.events VALUES (1);"
remote review 100-1
read -r reviewed_file reviewed_pos _ <<< "$(sql "$rds" 'SHOW BINARY LOG STATUS;')"
grep -Fq " $reviewed_file $reviewed_pos " "$TEST_BASE/failback-review-ready"
echo 'PASS: review anchored after both rotations and non-business events.'
sql "$rds" 'FLUSH BINARY LOGS; FLUSH BINARY LOGS;'
remote review-check 101-1 100-1
# An update without a row-count change must not be confused with a rotation.
sql "$rds" "UPDATE soldining.restaurants SET name='changed' WHERE id=1; FLUSH BINARY LOGS;"
remote status 101-1 > "$work/status"
grep -Fq '[soldining]' "$work/status"
if grep -qE 'PRIVATE_ROW|changed|UPDATE soldining' "$work/status"; then exit 1; fi
if remote review-check 101-1 100-1 > "$work/blocked" 2>&1; then exit 1; fi
grep -Fq 'rows or schema changed' "$work/blocked"
echo 'PASS: same-count row mutation blocked.'
sql "$rds" "UPDATE soldining.restaurants SET name='한식' WHERE id=1; FLUSH BINARY LOGS;"
# Same contents again, but there was a transaction in an intermediate binlog.
if remote review-check 101-1 100-1 > "$work/blocked" 2>&1; then exit 1; fi
grep -Fq 'Cannot prove rotation only' "$work/blocked"
echo 'PASS: reverted transaction in intermediate log blocked.'
remote snapshot-check 110-1
[[ -s "$TEST_BASE/failback-reviews/before-110-1/failback-review-ready" ]]
[[ ! -e "$TEST_BASE/failback-review-ready" ]]
SNAPSHOT_PROOF=$(printf 'snapshot-110' | sha256sum | cut -d' ' -f1)
remote review 110-1
sql "$ec2" "UPDATE soldining.restaurants SET name='EC2 baseline' WHERE id=1;"
sql "$rds" 'FLUSH BINARY LOGS;'
remote backup 120-1 110-1
sql "$ec2" "UPDATE soldining.restaurants SET name='after backup' WHERE id=1;"
sql "$rds" 'SET GLOBAL read_only=OFF; FLUSH BINARY LOGS;'
remote seed 120-1 110-1
[[ $(sql "$rds" 'SELECT name FROM soldining.restaurants;') == 'EC2 baseline' ]]
sql "$rds" 'SET GLOBAL read_only=ON;'
remote confirm-ro 120-1
remote reverse-start 120-1
[[ $(sql "$rds" 'SELECT name FROM soldining.restaurants;') == 'after backup' ]]
# Simulate interruption after START but before writing the ready marker.
mv "$TEST_BASE/failback-reverse-ready" "$work/previous-ready"
remote reverse-start 120-1
remote cutover-check 130-1 120-1
sql "$ec2" "UPDATE soldining.restaurants SET name='마지막 예약' WHERE id=1;"
remote fence-and-drain 130-1 120-1
sql "$rds" 'SET GLOBAL read_only=OFF;'
remote forward-start 130-1 120-1
sql "$rds" "UPDATE soldining.restaurants SET name='RDS active' WHERE id=1;"
remote finalize 130-1 120-1
[[ $(sql "$ec2" 'SELECT name FROM soldining.restaurants;') == 'RDS active' ]]
[[ ! -e "$TEST_BASE/primary-promoted" ]]
echo 'PASS: isolated MySQL review, backup, seed, reverse replication, drain and forward replication.'
