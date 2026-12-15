#!/usr/bin/env bash
# Debezium outbox 커넥터 등록·갱신 (PUT이라 다시 실행해도 안전하다)
#
#   ~/lab/register-connectors.sh
#
# 앱(Market·MP)이 한 번 떠서 Flyway로 outbox 테이블을 만든 뒤에 실행한다.
# 커넥터 설정은 저장소의 infra/debezium/connectors/*.json을 그대로 쓰고 비밀번호만 바꾼다.
# 호스트 이름(market-mysql, member-point-mysql, kafka:29092)은 /etc/hosts가 사설 IP로 풀어 준다.
set -euo pipefail
# shellcheck disable=SC1090
. ~/lab/bench.env.aws

CONNECTORS="market-outbox memberpoint-outbox"
dir=~/todongsan/infra/debezium/connectors

for name in $CONNECTORS; do
  jq --arg pw "$DEBEZIUM_PASSWORD" '.["database.password"] = $pw' "$dir/$name.json" \
    | curl -sf -X PUT -H 'Content-Type: application/json' --data @- \
        "$CONNECT_URL/connectors/$name/config" > /dev/null
  echo "registered $name"
done

sleep 3
for name in $CONNECTORS; do
  curl -s "$CONNECT_URL/connectors/$name/status" | jq -c '{name, connector: .connector.state, tasks: [.tasks[].state]}'
done
