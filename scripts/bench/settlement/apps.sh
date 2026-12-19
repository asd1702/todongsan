#!/usr/bin/env bash
# 실험용 앱 기동/중지 (docs/architecture/ASYNC_POINT_FLOW.md §15.2)
#
#   ./scripts/bench/settlement/apps.sh build                     # bootJar 빌드 (코드 변경 시)
#   ./scripts/bench/settlement/apps.sh start <sync|async> [member_id|market_id]
#   MP_APP_ARGS="--spring.kafka.consumer.max-poll-records=200" ./scripts/bench/settlement/apps.sh start async   # MP에만 추가 인자
#   MARKET_APP_ARGS="--spring.kafka.consumer.max-poll-records=500" ./scripts/bench/settlement/apps.sh start async # Market에만 추가 인자
#   ONLY_MARKET=1 ./scripts/bench/settlement/apps.sh start async  # Market만 재기동 (MP는 떠 있는 그대로, 콜드 스타트 분리 측정)
#   ONLY_MP=1 ./scripts/bench/settlement/apps.sh start async      # MP만 재기동 (Market은 떠 있는 그대로)
#   ./scripts/bench/settlement/apps.sh stop
#   ./scripts/bench/settlement/apps.sh status
#
# 실험 조건: 두 모드 모두 Market의 MP 클라이언트는 http, 실험과 무관한 스케줄러(대사, 신뢰도, outbox 삭제)는 off.
# 정산 재시도 스케줄러는 기본값 그대로 둔다 (sync timeout 시 실제 복구 경로).
# 현재 설정은 reports/bench/settlement/apps.state에 기록하고 run.sh가 읽는다.
#
# BENCH_TARGET=aws (docs/infra/AWS_BENCH_LAB.md §4): 앱 호스트(app-market, app-mp)에서 ECR 이미지를 컨테이너로 띄운다.
#   BENCH_APP_VERSION=<커밋 sha>  띄울 이미지 태그 (기본: 이 저장소 HEAD). 이미지는 ~/lab/build-images.sh로 만든다
#   BENCH_JAVA_OPTS="-Xms2g -Xmx2g"  JVM 인자 (기본값)
#   build는 이미지가 ECR에 있는지만 확인한다. 로그는 같은 경로(mp.log, market.log)로 따라 받는다.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# shellcheck source=../lib/target.sh
. "$ROOT/scripts/bench/lib/target.sh"
OUT="$ROOT/reports/bench/settlement"
STATE="$OUT/apps.state"
mkdir -p "$OUT"
mp_log="$OUT/mp.log"; market_log="$OUT/market.log"

wait_ready() { # wait_ready <log> <started-pattern> <label>
  for _ in $(seq 1 120); do
    if grep -q "$2" "$1" 2>/dev/null && [ "$(grep -c 'partitions assigned' "$1")" -ge 3 ]; then
      echo "$3 ready"; return 0
    fi
    if grep -q "APPLICATION FAILED TO START" "$1" 2>/dev/null; then break; fi
    sleep 1
  done
  echo "$3 failed to start: $1" >&2; tail -20 "$1" >&2; exit 1
}

# 차감 경로 워밍업(ApplicationRunner)이 끝나야 readiness UP. 로드밸런서·k8s처럼 그 뒤에 트래픽을 보낸다 (SPEND_CIRCUIT_BREAKER.md §6)
# 워밍업·readiness가 생기기 전 버전(1129184 이전, 예: 85a05c7)은 readiness가 404 → health UP으로 대신한다.
wait_mp_ready() {
  local code
  for _ in $(seq 1 120); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$BENCH_MP_URL/actuator/health/readiness" || true)
    if [ "$code" = 200 ]; then return 0; fi
    case "$code" in
      404) # readiness 프로브가 생기기 전 버전 → health UP으로 대신
        curl -s "$BENCH_MP_URL/actuator/health" | grep -q '"UP"' && { echo "member-point: no readiness probe (older version), health UP"; return 0; } ;;
      401|403) # actuator가 인증 뒤에 있던 버전 (예: 85a05c7) → 앞의 Started 로그로 판정
        echo "member-point: actuator secured (older version), started log only"; return 0 ;;
    esac
    sleep 0.5
  done
  echo "member-point readiness not UP" >&2; exit 1
}

write_state() { # write_state <mode> <key>
  printf 'MODE=%s\nKEY=%s\nSTARTED=%s\nTARGET=%s\nVERSION=%s\n' "$1" "$2" "$(date '+%Y-%m-%dT%H:%M:%S')" "$BENCH_TARGET" "${APP_VERSION:-local-jar}" > "$STATE"
  bench_record_env "$OUT/env.txt" || true
  cat "$STATE"
}

# ── local: 호스트에서 bootJar 직접 실행 (Windows) ─────────────────────────────

jar_of() { ls "$ROOT/$1/build/libs/"*.jar 2>/dev/null | grep -v -- '-plain' | head -1; }

pid_on_port() { netstat -ano 2>/dev/null | awk -v p=":$1" '$2 ~ p"$" && $4 == "LISTENING" {print $5; exit}'; }

local_stop() { # local_stop [ports...] (기본 8080 8082)
  for port in ${@:-8080 8082}; do
    local pid
    pid="$(pid_on_port "$port")"
    if [ -n "$pid" ]; then
      taskkill //F //PID "$pid" > /dev/null && echo "stopped port $port (pid $pid)"
    fi
  done
}

local_start() { # local_start <mode> <key>
  local mode="$1" key="$2" market_jar mp_jar
  market_jar="$(jar_of market-service)"; mp_jar="$(jar_of member-point-service)"
  if [ -z "$market_jar" ] || [ -z "$mp_jar" ]; then echo "jar 없음: apps.sh build 먼저" >&2; exit 1; fi
  if [ "${ONLY_MARKET:-}" = 1 ]; then local_stop 8082; elif [ "${ONLY_MP:-}" = 1 ]; then local_stop 8080; else local_stop; fi

  [ "${ONLY_MARKET:-}" = 1 ] || {
  DB_URL='jdbc:mysql://localhost:3307/memberpoint?useSSL=false&serverTimezone=Asia/Seoul&characterEncoding=UTF-8&allowPublicKeyRetrieval=true' \
  DB_USERNAME=memberpoint_user DB_PASSWORD=memberpoint-local-password \
  JWT_SECRET=bench-jwt-secret-must-be-32-chars-long CRYPTO_AES_KEY='bench-aes-key-must-be-32-chars!!' \
  MARKET_POINT_REQUESTS_CONSUMER_ENABLED=true POINT_OUTBOX_CLEANUP_SCHEDULER_ENABLED=false \
    nohup java -jar "$mp_jar" --spring.jpa.show-sql=false --logging.level.org.hibernate.SQL=WARN \
      --logging.level.com.todongsan.memberpointservice=INFO ${MP_APP_ARGS:-} > "$mp_log" 2>&1 &
  wait_ready "$mp_log" "Started MemberPointServiceApplication" "member-point"
  wait_mp_ready
  }

  [ "${ONLY_MP:-}" = 1 ] || {
  MARKET_POINT_TRANSPORT_MODE="$mode" MARKET_POINT_REQUEST_KEY="${key/na/member_id}" MARKET_POINT_RESULTS_CONSUMER_ENABLED=true \
  MEMBER_POINT_CLIENT_MODE=http MEMBER_POINT_SERVICE_URL=http://localhost:8080 \
  MARKET_OUTBOX_CLEANUP_SCHEDULER_ENABLED=false MARKET_REPUTATION_UPDATE_SCHEDULER_ENABLED=false \
    nohup java -jar "$market_jar" --market.scheduler.prediction-reconciliation.enabled=false ${MARKET_APP_ARGS:-} > "$market_log" 2>&1 &
  wait_ready "$market_log" "Started MarketServiceApplication" "market"
  }
}

# ── aws: 앱 호스트에서 ECR 이미지를 컨테이너로 (infra/aws) ───────────────────

APP_VERSION=""
if [ "$BENCH_TARGET" = aws ]; then
  APP_VERSION="${BENCH_APP_VERSION:-$(git -C "$ROOT" rev-parse --short=7 HEAD)}"
fi
JAVA_OPTS_AWS="${BENCH_JAVA_OPTS:--Xms2g -Xmx2g}"
image_of() { echo "$ECR_REGISTRY/todongsan-bench/$1:$APP_VERSION"; }

aws_stop() { # aws_stop [mp] [market] (기본 둘 다)
  for app in ${@:-mp market}; do
    case "$app" in
      mp)     bench_docker app-mp rm -f member-point-service > /dev/null 2>&1 && echo "stopped member-point-service" || true ;;
      market) bench_docker app-market rm -f market-service > /dev/null 2>&1 && echo "stopped market-service" || true ;;
    esac
  done
}

follow_log() { # follow_log <host> <container> <log>: 컨테이너가 지워지면 저절로 끝난다
  : > "$3"
  nohup ssh -o BatchMode=yes -o ServerAliveInterval=30 "$1" "docker logs -f $2" < /dev/null > "$3" 2>&1 &
  disown || true
}

aws_check_images() {
  local svc
  for svc in market-service member-point-service; do
    aws ecr describe-images --region "$AWS_REGION" --repository-name "todongsan-bench/$svc" \
      --image-ids imageTag="$APP_VERSION" > /dev/null 2>&1 \
      || { echo "ECR에 $svc:$APP_VERSION 이미지 없음: ~/lab/build-images.sh $APP_VERSION 먼저" >&2; exit 1; }
  done
  echo "images ok: $APP_VERSION"
}

aws_start() { # aws_start <mode> <key>
  local mode="$1" key="$2"
  if [ "${ONLY_MARKET:-}" = 1 ]; then aws_stop market; elif [ "${ONLY_MP:-}" = 1 ]; then aws_stop mp; else aws_stop; fi

  [ "${ONLY_MARKET:-}" = 1 ] || {
  # shellcheck disable=SC2086 # MP_APP_ARGS는 공백으로 나눠 넘긴다 (local과 같다)
  bench_docker app-mp run -d --name member-point-service --network host \
    -e TZ=Asia/Seoul -e JAVA_OPTS="$JAVA_OPTS_AWS" \
    -e DB_URL="jdbc:mysql://member-point-mysql:3306/memberpoint?useSSL=false&serverTimezone=Asia/Seoul&characterEncoding=UTF-8&allowPublicKeyRetrieval=true" \
    -e DB_USERNAME="$MEMBERPOINT_DB_USERNAME" -e DB_PASSWORD="$MEMBERPOINT_DB_PASSWORD" \
    -e JWT_SECRET=bench-jwt-secret-must-be-32-chars-long -e CRYPTO_AES_KEY='bench-aes-key-must-be-32-chars!!' \
    -e KAFKA_BOOTSTRAP_SERVERS="$KAFKA_BOOTSTRAP" \
    -e MARKET_POINT_REQUESTS_CONSUMER_ENABLED=true -e POINT_OUTBOX_CLEANUP_SCHEDULER_ENABLED=false \
    "$(image_of member-point-service)" \
    --spring.jpa.show-sql=false --logging.level.org.hibernate.SQL=WARN \
    --logging.level.com.todongsan.memberpointservice=INFO ${MP_APP_ARGS:-} > /dev/null
  follow_log app-mp member-point-service "$mp_log"
  wait_ready "$mp_log" "Started MemberPointServiceApplication" "member-point"
  wait_mp_ready
  }

  [ "${ONLY_MP:-}" = 1 ] || {
  # shellcheck disable=SC2086
  bench_docker app-market run -d --name market-service --network host \
    -e TZ=Asia/Seoul -e JAVA_OPTS="$JAVA_OPTS_AWS" \
    -e DB_HOST=market-mysql -e DB_PORT=3306 -e DB_USERNAME="$MARKET_DB_USERNAME" -e DB_PASSWORD="$MARKET_DB_PASSWORD" \
    -e KAFKA_BOOTSTRAP_SERVERS="$KAFKA_BOOTSTRAP" \
    -e MARKET_POINT_TRANSPORT_MODE="$mode" -e MARKET_POINT_REQUEST_KEY="${key/na/member_id}" -e MARKET_POINT_RESULTS_CONSUMER_ENABLED=true \
    -e MEMBER_POINT_CLIENT_MODE=http -e MEMBER_POINT_SERVICE_URL="$BENCH_MP_URL" \
    -e MARKET_OUTBOX_CLEANUP_SCHEDULER_ENABLED=false -e MARKET_REPUTATION_UPDATE_SCHEDULER_ENABLED=false \
    "$(image_of market-service)" \
    --market.scheduler.prediction-reconciliation.enabled=false ${MARKET_APP_ARGS:-} > /dev/null
  follow_log app-market market-service "$market_log"
  wait_ready "$market_log" "Started MarketServiceApplication" "market"
  }
}

# ── 명령 ────────────────────────────────────────────────────────────────────

case "${1:-}" in
  build)
    if [ "$BENCH_TARGET" = aws ]; then aws_check_images; exit 0; fi
    (cd "$ROOT/market-service" && ./gradlew bootJar -q --no-daemon)
    (cd "$ROOT/member-point-service" && ./gradlew bootJar -q --no-daemon)
    echo "market: $(jar_of market-service)"; echo "mp:     $(jar_of member-point-service)"
    ;;
  start)
    mode="${2:?sync|async}"; key="${3:-member_id}"
    [ "$mode" = "sync" ] && key="na"   # sync는 Kafka key를 쓰지 않는다
    rm -f "$STATE"
    if [ "$BENCH_TARGET" = aws ]; then aws_start "$mode" "$key"; else local_start "$mode" "$key"; fi
    write_state "$mode" "$key"
    ;;
  stop)
    if [ "$BENCH_TARGET" = aws ]; then aws_stop; else local_stop; fi
    rm -f "$STATE"
    ;;
  status)
    [ -f "$STATE" ] && cat "$STATE" || echo "no state"
    if [ "$BENCH_TARGET" = aws ]; then
      for h in app-mp app-market; do echo "$h: $(bench_docker "$h" ps --format '{{.Names}} {{.Image}} {{.Status}}' 2> /dev/null)"; done
    else
      echo "port 8080 pid=$(pid_on_port 8080) / port 8082 pid=$(pid_on_port 8082)"
    fi
    ;;
  *) sed -n '2,12p' "$0"; exit 1 ;;
esac
