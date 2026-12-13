#!/bin/bash
# Disposable local MySQL pair. No AWS APIs, published ports or real secrets.
# Run the real promotion and failback SQL. Use local fixtures for AWS, including
# fencing the test source with docker stop and mapping RDS procedures to MySQL.
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")/../.."
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS DOCKER_TLS_VERIFY DOCKER_CERT_PATH
export DOCKER_HOST=unix:///var/run/docker.sock
work=$(mktemp -d)
export TEST_BASE=$work/base TEST_EC2=sol-test-ec2-$$ RDS_HOST=sol-test-rds-$$
network=sol-test-net-$$
target_image=mysql:8.4.13
rds_image=$target_image
case "${1:-}" in
    --upgrade) rds_image=mysql:8.4.11 ;;
    '') ;;
    *) echo 'Usage: bash tests/ha/mysql-failback.sh [--upgrade]' >&2; exit 2 ;;
esac
cleanup() {
    for id in "${ec2:-}" "${rds:-}"; do
        if [[ -n "$id" ]]; then docker rm -fv "$id" >/dev/null; fi
    done
    if [[ -n "${volume:-}" ]]; then docker volume rm "$volume" >/dev/null; fi
    if [[ -n "${net_id:-}" ]]; then docker network rm "$net_id" >/dev/null; fi
    rm -rf "$work"
}
trap cleanup EXIT
net_id=$(docker network create --internal "$network")
volume=$(docker volume create "sol-test-rds-data-$$-$RANDOM")
start() {
    local name=$1 sid=$2 log=$3 image=$target_image
    local mount=()
    if [[ "$name" == "$RDS_HOST" ]]; then
        image=$rds_image
        mount=(-v "$volume:/var/lib/mysql")
    fi
    shift 3
    docker run -d --name "$name" --network "$network" \
      -e MYSQL_ALLOW_EMPTY_PASSWORD=yes -e MYSQL_ROOT_HOST=localhost \
      "${mount[@]}" "$image" --server-id="$sid" --log-bin="$log" --innodb-buffer-pool-size=64M --innodb-redo-log-capacity=24M \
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
SET GLOBAL read_only=OFF;"
mkdir "$TEST_BASE"
touch "$TEST_BASE/bootstrap-complete"
sql "$rds" 'SELECT @@server_uuid;' > "$TEST_BASE/replication-complete"
# Exercise a real TLS channel before promotion. The EC2 app logs in using its IP.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$REPLICA_IP" \
    -addext "subjectAltName=IP:$REPLICA_IP" -keyout "$work/ec2.key" -out "$work/ec2.crt" 2>/dev/null
docker cp "$work/ec2.crt" "$ec2:/tmp/ec2.crt"
docker cp "$work/ec2.key" "$ec2:/tmp/ec2.key"
docker exec "$ec2" chown mysql:mysql /tmp/ec2.crt /tmp/ec2.key
read -r source_file source_pos _ <<< "$(sql "$rds" 'SHOW BINARY LOG STATUS;')"
sql "$ec2" "SET GLOBAL ssl_cert='/tmp/ec2.crt'; SET GLOBAL ssl_key='/tmp/ec2.key';
ALTER INSTANCE RELOAD TLS;
CREATE USER 'soldining_app'@'%' IDENTIFIED BY '$TEST_PASSWORD' REQUIRE SSL;
GRANT SELECT,INSERT,UPDATE,DELETE ON soldining.* TO 'soldining_app'@'%';
SET GLOBAL read_only=ON; SET GLOBAL super_read_only=ON;
CHANGE REPLICATION SOURCE TO SOURCE_HOST='$RDS_HOST', SOURCE_PORT=3306,
 SOURCE_USER='soldining_repl', SOURCE_PASSWORD='$TEST_PASSWORD', SOURCE_SSL=1,
 SOURCE_SSL_CA='/tmp/ha.crt', SOURCE_SSL_VERIFY_SERVER_CERT=1, SOURCE_CONNECT_RETRY=5,
 SOURCE_LOG_FILE='$source_file', SOURCE_LOG_POS=$source_pos;
START REPLICA;"
reserve() {
    sql "$1" "USE soldining;
        INSERT INTO reservations(member_sub,restaurant_id,menu_id,visit_date,visit_time,guests,unit_price)
        VALUES ('test-$2',1,1,'2035-02-01','12:00:00',2,12500);"
}
assert_reservations() {
    local observed
    observed=$(sql "$1" "SELECT GROUP_CONCAT(member_sub ORDER BY id) FROM soldining.reservations;")
    [[ "$observed" == "$2" ]] || { echo "Unexpected reservations: $observed" >&2; exit 1; }
}
sql "$rds" "USE soldining;
    INSERT INTO menus(restaurant_id,name,price) VALUES(1,'정식',12500);
    INSERT INTO restaurant_requests(owner_sub,submission_key,payload) VALUES('demo','fixture',JSON_OBJECT('name','테스트'));"
reserve "$rds" 1
read -r source_file source_pos _ <<< "$(sql "$rds" 'SHOW BINARY LOG STATUS;')"
[[ $(sql "$ec2" "SELECT SOURCE_POS_WAIT('$source_file',$source_pos,30);") =~ ^[0-9]+$ ]]
assert_reservations "$ec2" test-1
echo 'PASS: initial RDS reservation replicated to the read-only EC2 standby.'
sql "$rds" 'SET PERSIST read_only=ON;'
docker stop --time 60 "$rds" >/dev/null
[[ $(docker inspect -f '{{.State.Running}}' "$rds") == false ]]
# Never use the host AWS CLI or EC2 paths for the isolated promotion.
cat > "$work/promotion" <<'PROMOTE'
aws() {
    [[ "$1:$2" == secretsmanager:get-secret-value ]] || return 1
    printf '{"username":"soldining_app","password":"%s","host":"%s","port":3306,"dbname":"soldining","ca_pem":"test"}\n' \
        "$TEST_PASSWORD" "$REPLICA_IP"
}
PROMOTE
# shellcheck disable=SC2016
sed -e 's|^BASE=.*|BASE=$TEST_BASE|' -e 's|^CONTAINER=.*|CONTAINER=$TEST_EC2|' \
    -e 's|/etc/sol-tls/ca.pem|/tmp/ec2.crt|g' db/promote-replica.sh >> "$work/promotion"
MODE=promote FAILOVER_TYPE=unplanned APP_SECRET_ARN=app bash "$work/promotion"
[[ -f "$TEST_BASE/primary-promoted" && $(sql "$ec2" 'SELECT @@read_only,@@super_read_only;') == $'0\t0' ]]
reserve "$ec2" 2
docker start "$rds" >/dev/null
for _ in {1..60}; do
    [[ $(sql "$rds" 'SELECT @@read_only;' 2>/dev/null) == 1 ]] && break
    sleep 1
done
[[ $(sql "$rds" 'SELECT @@read_only;') == 1 ]]
sql "$rds" "SET GLOBAL ssl_cert='/tmp/ha.crt'; SET GLOBAL ssl_key='/tmp/ha.key'; ALTER INSTANCE RELOAD TLS;"
assert_reservations "$rds" test-1
echo 'PASS: EC2_PRIMARY accepted a new reservation while the old source was stopped.'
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
if [[ "$rds_image" != "$target_image" ]]; then
    if remote snapshot-check 80-1 > "$work/blocked" 2>&1; then exit 1; fi
    grep -F 'Patch version mismatch: EC2=8.4.13 RDS=8.4.11' "$work/blocked"
    [[ ! -e "$TEST_BASE/failback-snapshot-pending" ]]
    echo 'PASS: mixed patch versions stopped before snapshot or restore.'
    # Only the disposable container changes. Preserve the old server UUID and data.
    docker stop --time 60 "$rds" >/dev/null
    docker rm "$rds" >/dev/null
    rds_image=$target_image
    rds=$(start "$RDS_HOST" 1001 mysql-bin-changelog)
    for _ in {1..120}; do
        [[ $(sql "$rds" 'SELECT @@port;' 2>/dev/null) == 3306 ]] && break
        sleep 1
    done
    [[ $(sql "$rds" 'SELECT @@server_uuid;') == "$(cat "$TEST_BASE/replication-complete")" ]]
    [[ $(sql "$rds" 'SELECT @@version,@@read_only;') == $'8.4.13\t1' ]]
    docker cp "$work/cert" "$rds:/tmp/ha.crt"
    docker cp "$work/key" "$rds:/tmp/ha.key"
    docker exec "$rds" chown mysql:mysql /tmp/ha.crt /tmp/ha.key
    sql "$rds" "SET GLOBAL ssl_cert='/tmp/ha.crt'; SET GLOBAL ssl_key='/tmp/ha.key'; ALTER INSTANCE RELOAD TLS;"
    assert_reservations "$rds" test-1
    echo 'PASS: isolated 8.4.11 data upgraded in place to 8.4.13, UUID, fence and original reservation intact.'
fi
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
grep -Fq 'Unverified binlog interval' "$work/blocked"
echo 'PASS: reverted transaction in intermediate log blocked.'
remote snapshot-check 110-1
[[ -s "$TEST_BASE/failback-reviews/before-110-1/failback-review-ready" ]]
[[ ! -e "$TEST_BASE/failback-review-ready" ]]
SNAPSHOT_PROOF=$(printf 'snapshot-110' | sha256sum | cut -d' ' -f1)
remote review 110-1
sql "$ec2" "UPDATE soldining.restaurants SET name='EC2 baseline' WHERE id=1;"
sql "$rds" 'FLUSH BINARY LOGS;'
remote backup 120-1 110-1
reserve "$ec2" 3
sql "$ec2" "UPDATE soldining.restaurants SET name='after backup' WHERE id=1;"
sql "$rds" 'SET GLOBAL read_only=OFF; FLUSH BINARY LOGS;'
remote seed 120-1 110-1
assert_reservations "$rds" test-1,test-2
[[ $(sql "$rds" 'SELECT name FROM soldining.restaurants;') == 'EC2 baseline' ]]
sql "$rds" 'SET GLOBAL read_only=ON;'
remote confirm-ro 120-1
remote reverse-start 120-1
assert_reservations "$rds" test-1,test-2,test-3
echo 'PASS: reverse replication applied the reservation created after the dump.'
[[ $(sql "$rds" 'SELECT name FROM soldining.restaurants;') == 'after backup' ]]
# Simulate interruption after START but before writing the ready marker.
mv "$TEST_BASE/failback-reverse-ready" "$work/previous-ready"
remote reverse-start 120-1
if remote cutover-check 130-1 119-1 > "$work/blocked" 2>&1; then exit 1; fi
grep -Fq 'Seed run ID does not match' "$work/blocked"
[[ $(sql "$ec2" 'SELECT @@read_only;') == 0 ]]
echo 'PASS: stale seed rejected before fencing EC2.'
remote cutover-check 130-1 120-1
reserve "$ec2" 4
sql "$ec2" "UPDATE soldining.restaurants SET name='마지막 예약' WHERE id=1;"
remote fence-and-drain 130-1 120-1
assert_reservations "$rds" test-1,test-2,test-3,test-4
if reserve "$ec2" blocked > "$work/blocked" 2>&1; then exit 1; fi
grep -q 'ERROR 1290' "$work/blocked"
echo 'PASS: EC2 final reservation applied and further writes refused.'
sql "$rds" 'SET GLOBAL read_only=OFF;'
remote forward-start 130-1 120-1
reserve "$rds" 5
sql "$rds" "UPDATE soldining.restaurants SET name='RDS active' WHERE id=1;"
remote finalize 130-1 120-1
for id in "$ec2" "$rds"; do assert_reservations "$id" test-1,test-2,test-3,test-4,test-5; done
[[ $(sql "$ec2" 'SELECT @@read_only,@@super_read_only;') == $'1\t1' ]]
[[ $(sql "$rds" 'SELECT @@read_only,@@super_read_only;') == $'0\t0' ]]
echo 'PASS: 5/5 reservations on both databases after returning writes to RDS.'
[[ $(sql "$ec2" 'SELECT name FROM soldining.restaurants;') == 'RDS active' ]]
[[ ! -e "$TEST_BASE/primary-promoted" ]]
echo 'PASS: isolated MySQL review, backup, seed, reverse replication, drain and forward replication.'
