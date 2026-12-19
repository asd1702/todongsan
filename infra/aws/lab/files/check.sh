#!/usr/bin/env bash
# lab 기동 점검: 호스트 부팅 완료, MySQL 설정값, Kafka Connect, 호스트 시계
#
#   ~/lab/check.sh
#
# MySQL 설정값은 측정 조건이므로 결과에도 남긴다 (fsync 설정, redo 용량, 버퍼 풀, 버전).
set -uo pipefail
# shellcheck disable=SC1090
. ~/lab/bench.env.aws

echo "## hosts (cloud-init / vCPU / clock offset)"
for h in db-market db-mp app-market app-mp kafka; do
  printf '%-11s ' "$h"
  ssh -o ConnectTimeout=5 -o BatchMode=yes "$h" \
    'printf "%s / %s cpu / " "$(cloud-init status | cut -d" " -f2)" "$(nproc)"; chronyc tracking | grep "System time" | cut -d: -f2' \
    2> /dev/null || echo "unreachable"
done
printf '%-11s %s\n' "loadgen" "$(chronyc tracking | grep 'System time' | cut -d: -f2)"

echo
echo "## MySQL"
q() { MYSQL_PWD="$2" mysql -h "$1" -uroot -N -e "$3" 2> /dev/null; }
cols="SELECT VERSION(), @@innodb_flush_log_at_trx_commit, @@sync_binlog, @@innodb_redo_log_capacity, @@innodb_buffer_pool_size, @@binlog_format, @@gtid_mode"
echo "host                 version  flush_log sync_binlog redo buffer_pool binlog gtid"
printf '%-20s ' market-mysql;       q market-mysql "$MARKET_MYSQL_ROOT_PASSWORD" "$cols" || echo "FAIL"
printf '%-20s ' member-point-mysql; q member-point-mysql "$MEMBERPOINT_MYSQL_ROOT_PASSWORD" "$cols" || echo "FAIL"

echo
echo "## Kafka Connect ($CONNECT_URL)"
curl -sf "$CONNECT_URL/" | jq -c '{version, kafka_cluster_id}' 2> /dev/null || echo "FAIL"
echo "connectors: $(curl -sf "$CONNECT_URL/connectors" 2> /dev/null || echo FAIL)"

echo
echo "## tools"
echo "k6:    $(k6 version 2> /dev/null | head -1)"
echo "mysql: $(mysql --version 2> /dev/null)"
echo "java:  $(java -version 2>&1 | head -1)"
